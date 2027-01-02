{
  pkgs,
  lib,
  config,
  ...
}: let
  cfg = config.universe.sunshine;
  useDgpu = config.universe.dgpu-isolate.enable;

  webUiPort = 47990;
  waylandSocket = "wayland-sunshine";
  inputGroup = "sunshine-input";

  dgpuCardNode = lib.optionalString useDgpu "/dev/dri/by-path/pci-${config.universe.dgpu-isolate.dgpuPciAddress}-card";
  dgpuRenderNode = lib.optionalString useDgpu "/dev/dri/by-path/pci-${config.universe.dgpu-isolate.dgpuPciAddress}-render";
  dgpuWrapper = lib.optionalString useDgpu "/run/current-system/sw/bin/${config.universe.dgpu-isolate.wrapperName}";
  dgpuVkDevice =
    if useDgpu && config.universe.dgpu-isolate.dgpuVulkanDevice != null
    then lib.removeSuffix "!" config.universe.dgpu-isolate.dgpuVulkanDevice
    else null;

  defaultWebUiHosts =
    [
      config.networking.hostName
      "${config.networking.hostName}.local"
    ]
    ++ lib.optional (config.networking.domain != null && config.networking.domain != "") "${config.networking.hostName}.${config.networking.domain}";

  csrfAllowedOrigins = lib.concatMapStringsSep "," (
    host: "https://${host}:${toString webUiPort},https://${host}"
  ) (lib.unique (defaultWebUiHosts ++ cfg.webUiHosts));

  inputBridge = import ./sunshine-input-bridge.nix {inherit pkgs;};

  # 1. Isolate Sunshine's virtual keyboard/mouse/touch/pen devices from seat0 (KWin/Plasma)
  #    so Moonlight input never leaks into the main desktop or terminal.
  #    Virtual gamepads are intentionally left untouched so Steam/games read them directly.
  # 2. Grant the sunshine-input group rw access to Valve hidraw devices (e.g. Steam Controller
  #    Puck) so they work even when streaming via linger without an active Plasma seat.
  inputUdevRules = pkgs.writeTextFile {
    name = "sunshine-input-isolate-udev-rules";
    destination = "/lib/udev/rules.d/72-sunshine-input-isolate.rules";
    text = ''
      ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event[0-9]*", \
        ATTRS{name}=="libvirtualhid Keyboard|libvirtualhid Mouse|libvirtualhid Mouse (Absolute)|libvirtualhid Touch*|libvirtualhid Trackpad*|libvirtualhid Pen*", \
        ENV{LIBINPUT_IGNORE_DEVICE}="1", TAG-="seat", TAG-="uaccess", ENV{ID_FOR_SEAT}="", \
        GROUP="${inputGroup}", MODE="0660"

      ACTION!="remove", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", \
        ATTRS{idVendor}=="28de", GROUP="${inputGroup}", MODE="0660"
      ACTION!="remove", SUBSYSTEM=="hidraw", KERNEL=="hidraw*", \
        IMPORT{parent}="HID_*", ENV{HID_ID}=="*:000028DE:*", GROUP="${inputGroup}", MODE="0660"
    '';
  };

  labwcConfigDir = pkgs.writeTextDir "rc.xml" ''
    <?xml version="1.0"?>
    <labwc_config>
      <core>
        <decoration>client</decoration>
        <gap>0</gap>
      </core>
      <focus>
        <followMouse>no</followMouse>
      </focus>
      <windowRules>
        <windowRule identifier="gamescope" serverDecoration="no">
          <action name="Focus"/>
        </windowRule>
      </windowRules>
    </labwc_config>
  '';

  # mangoapp uses GLFW + X11 atoms (XInternAtom); with gamescope --expose-wayland,
  # GLFW 3.4 picks the Wayland backend when WAYLAND_DISPLAY is set and segfaults
  # calling glfwGetX11Display(). Force X11 for mangoapp only.
  mangoappWrapped = pkgs.writeShellScriptBin "mangoapp" ''
    exec env -u WAYLAND_DISPLAY ${pkgs.mangohud}/bin/mangoapp "$@"
  '';

  # Startup script executed by labwc (-s) inside the headless Wayland session.
  # labwc exports WAYLAND_DISPLAY and DISPLAY (XWayland) to this script.
  headlessStartup = pkgs.writeShellApplication {
    name = "sunshine-headless-startup";
    runtimeInputs = [
      inputBridge
      mangoappWrapped
      pkgs.coreutils
      pkgs.gamescope
      pkgs.mangohud
      pkgs.wlr-randr
    ];
    text = ''
      runtime_dir="''${XDG_RUNTIME_DIR:?}"
      env_file="$runtime_dir/sunshine-session.env"
      ready_file="$runtime_dir/sunshine-session.ready"
      socket_link="$runtime_dir/${waylandSocket}"

      WIDTH="${builtins.elemAt (lib.splitString "x" cfg.defaultResolution) 0}"
      HEIGHT="${builtins.elemAt (lib.splitString "x" cfg.defaultResolution) 1}"
      FPS="${toString cfg.defaultFps}"
      AUDIO_SINK="sink-sunshine-stereo"
      if [ -r "$env_file" ]; then
        # shellcheck disable=SC1090
        . "$env_file"
      fi

      # Expose the compositor socket at a stable path for Sunshine's wlr capture.
      ln -sfn "$runtime_dir/$WAYLAND_DISPLAY" "$socket_link"

      # Match the virtual headless output to the Moonlight client's requested mode
      # and wait briefly for labwc to commit the new output geometry before launching gamescope.
      wlr-randr --output HEADLESS-1 --custom-mode "''${WIDTH}x''${HEIGHT}@''${FPS}Hz" || true
      sleep 0.2

      # Bridge Sunshine's isolated uinput keyboard/mouse into this headless compositor.
      sunshine-input-bridge &

      # Signal sunshine-session start that the Wayland display is sized and ready.
      touch "$ready_file"

      # Route all Steam and game audio to the matching PipeWire virtual sink
      # (stereo, 5.1, or 7.1) for the connected Moonlight client.
      export PULSE_SINK="$AUDIO_SINK"
      export SDL_AUDIODRIVER="pulseaudio"
      export XDG_CURRENT_DESKTOP="gamescope"
      export XDG_SESSION_TYPE="wayland"
      export STEAM_GAMEPADUI="1"
      export ENABLE_GAMESCOPE_WSI="1"

      # Launch SteamOS-style Gamescope session nested fullscreen inside headless labwc,
      # and terminate the headless compositor when Gamescope/Steam exits.
      gamescope_args=(
        --backend wayland
        --fullscreen
        --borderless
        --force-windows-fullscreen
        --steam
        --expose-wayland
        --mangoapp
        --hide-cursor-delay 1000
        -W "$WIDTH" -H "$HEIGHT"
        -w "$WIDTH" -h "$HEIGHT"
        -r "$FPS"
      )
      ${lib.optionalString (dgpuVkDevice != null) ''
        gamescope_args+=(--prefer-vk-device "${dgpuVkDevice}")
      ''}
      gamescope "''${gamescope_args[@]}" -- \
        /run/current-system/sw/bin/steam -gamepadui -pipewire-dmabuf || true

      kill "$PPID" 2>/dev/null || true
    '';
  };

  # ExecStart for sunshine-headless.service. Runs labwc on the dGPU (when dgpu-isolate is enabled)
  # with the headless wlroots backend so it never touches physical displays or Plasma.
  headlessRunner = pkgs.writeShellApplication {
    name = "sunshine-headless-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.labwc
    ];
    text = ''
      export WLR_BACKENDS="headless"
      export WLR_LIBINPUT_NO_DEVICES="1"
      export XDG_SESSION_TYPE="wayland"
      unset DISPLAY WAYLAND_DISPLAY QT_QPA_PLATFORM

      ${lib.optionalString useDgpu ''
        export WLR_DRM_DEVICES="${dgpuCardNode}"
        exec "${dgpuWrapper}" labwc -C "${labwcConfigDir}" -s "${headlessStartup}/bin/sunshine-headless-startup"
      ''}
      ${lib.optionalString (!useDgpu) ''
        exec labwc -C "${labwcConfigDir}" -s "${headlessStartup}/bin/sunshine-headless-startup"
      ''}
    '';
  };

  # Lifecycle helper called by Sunshine's Steam Big Picture app (prep-cmd do/undo + cmd wait).
  sunshineSession = pkgs.writeShellApplication {
    name = "sunshine-session";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.procps
    ];
    text = ''
      runtime_dir="''${XDG_RUNTIME_DIR:?}"
      env_file="$runtime_dir/sunshine-session.env"
      ready_file="$runtime_dir/sunshine-session.ready"
      socket_link="$runtime_dir/${waylandSocket}"

      stop_session() {
        # Ask Steam to flush cloud saves cleanly before tearing down the cgroup.
        if systemctl --user is-active --quiet sunshine-headless.service; then
          /run/current-system/sw/bin/steam -shutdown >/dev/null 2>&1 || true
          for _ in $(seq 40); do
            if ! pgrep -u "$(id -u)" -x steam >/dev/null 2>&1; then
              break
            fi
            sleep 0.2
          done
        fi

        systemctl --user stop sunshine-headless.service >/dev/null 2>&1 || true
        rm -f "$ready_file" "$env_file" "$socket_link"

        # Restore the lightweight iGPU placeholder compositor so Sunshine's
        # pre-launch display/encoder check succeeds on the next connection
        # without holding any dGPU handles while idle.
        systemctl --user start sunshine-idle-wayland.service >/dev/null 2>&1 || true
      }

      start_session() {
        width="''${SUNSHINE_CLIENT_WIDTH:-${builtins.elemAt (lib.splitString "x" cfg.defaultResolution) 0}}"
        height="''${SUNSHINE_CLIENT_HEIGHT:-${builtins.elemAt (lib.splitString "x" cfg.defaultResolution) 1}}"
        fps="''${SUNSHINE_CLIENT_FPS:-${toString cfg.defaultFps}}"
        case "''${SUNSHINE_CLIENT_AUDIO_CONFIGURATION:-2.0}" in
          5.1*) audio_sink="sink-sunshine-surround51" ;;
          7.1*) audio_sink="sink-sunshine-surround71" ;;
          *) audio_sink="sink-sunshine-stereo" ;;
        esac

        ${lib.optionalString useDgpu ''
        if [ ! -e "${dgpuRenderNode}" ]; then
          echo "sunshine-session: dGPU render node ${dgpuRenderNode} is unavailable (is win-vm running?)" >&2
          exit 1
        fi
      ''}

        # Tear down any previous headless session and stop the idle iGPU placeholder
        # before starting the dGPU headless compositor on the same socket name.
        if systemctl --user is-active --quiet sunshine-headless.service; then
          systemctl --user stop sunshine-headless.service >/dev/null 2>&1 || true
        fi
        systemctl --user stop sunshine-idle-wayland.service >/dev/null 2>&1 || true
        rm -f "$ready_file" "$env_file" "$socket_link"

        # If Steam is already running on Plasma, shut it down so it re-opens inside
        # our headless Wayland session instead of opening Big Picture on the desktop.
        if pgrep -u "$(id -u)" -x steam >/dev/null 2>&1; then
          /run/current-system/sw/bin/steam -shutdown >/dev/null 2>&1 || true
          for _ in $(seq 50); do
            if ! pgrep -u "$(id -u)" -x steam >/dev/null 2>&1; then
              break
            fi
            sleep 0.2
          done
        fi

        umask 077
        cat >"$env_file" <<EOF
      WIDTH=$width
      HEIGHT=$height
      FPS=$fps
      AUDIO_SINK=$audio_sink
      EOF

        systemctl --user start sunshine-headless.service

        for _ in $(seq 75); do
          if [ -e "$ready_file" ] && [ -S "$socket_link" ]; then
            exit 0
          fi
          if ! systemctl --user is-active --quiet sunshine-headless.service; then
            echo "sunshine-session: sunshine-headless.service exited prematurely" >&2
            systemctl --user start sunshine-idle-wayland.service >/dev/null 2>&1 || true
            exit 1
          fi
          sleep 0.2
        done

        echo "sunshine-session: timed out waiting for headless Wayland compositor" >&2
        stop_session
        exit 1
      }

      wait_session() {
        while systemctl --user is-active --quiet sunshine-headless.service; do
          sleep 1
        done
      }

      case "''${1:-}" in
        start) start_session ;;
        stop) stop_session ;;
        wait) wait_session ;;
        *)
          echo "usage: sunshine-session {start|stop|wait}" >&2
          exit 2
          ;;
      esac
    '';
  };

  # Lightweight idle headless compositor (runs on the iGPU when dgpu-isolate is enabled)
  # so Sunshine's startup and pre-launch display/encoder probes always find wayland-sunshine
  # while keeping zero handles open on the discrete GPU.
  idleStartup = pkgs.writeShellApplication {
    name = "sunshine-idle-startup";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      ln -sfn "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" "$XDG_RUNTIME_DIR/${waylandSocket}"
    '';
  };

  idleRunner = pkgs.writeShellApplication {
    name = "sunshine-idle-runner";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.labwc
    ];
    text = ''
      export WLR_BACKENDS="headless"
      export WLR_LIBINPUT_NO_DEVICES="1"
      export XDG_SESSION_TYPE="wayland"
      unset DISPLAY WAYLAND_DISPLAY QT_QPA_PLATFORM
      ${lib.optionalString useDgpu ''
        export WLR_DRM_DEVICES="/dev/dri/igpu-card"
      ''}
      exec labwc -C "${labwcConfigDir}" -s "${idleStartup}/bin/sunshine-idle-startup"
    '';
  };

  settingsFormat = pkgs.formats.keyValue {};
  sunshineConfigFile = settingsFormat.generate "sunshine.conf" config.services.sunshine.settings;

  # Wrapper for sunshine.service: waits for wayland-sunshine from sunshine-idle-wayland.service,
  # then execs Sunshine with the dGPU group so it can encode via VAAPI on the RX 7900 XTX
  # when streaming while holding zero dGPU handles when idle.
  sunshineLaunch = pkgs.writeShellApplication {
    name = "sunshine-launch";
    runtimeInputs = [
      pkgs.coreutils
    ];
    text = ''
      runtime_dir="''${XDG_RUNTIME_DIR:?}"
      socket_link="$runtime_dir/${waylandSocket}"

      for _ in $(seq 50); do
        if [ -S "$socket_link" ]; then
          break
        fi
        sleep 0.1
      done

      export WAYLAND_DISPLAY="${waylandSocket}"
      unset DISPLAY QT_QPA_PLATFORM

      ${lib.optionalString useDgpu ''
        if [ -e "${dgpuRenderNode}" ]; then
          exec "${dgpuWrapper}" "${lib.getExe config.services.sunshine.package}" "${sunshineConfigFile}"
        fi
      ''}
      exec "${lib.getExe config.services.sunshine.package}" "${sunshineConfigFile}"
    '';
  };
in {
  options.universe.sunshine = {
    enable = lib.mkEnableOption "Contained headless Wayland Sunshine streaming server booting to Steam Big Picture";

    user = lib.mkOption {
      type = lib.types.str;
      default = "aurelia";
      description = "User account running the contained Sunshine and Steam Big Picture session.";
    };

    webUiHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["192.168.3.86" "100.126.133.73" "nuisance.atlas-ide.ts.net"];
      description = "Additional hostnames or IPs allowed for Sunshine Web UI CSRF origin checks (in addition to networking.hostName, .local, and networking.domain).";
    };

    defaultResolution = lib.mkOption {
      type = lib.types.str;
      default = "1920x1080";
      description = "Fallback virtual output resolution when the Moonlight client does not report one.";
    };

    defaultFps = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "Fallback virtual output refresh rate when the Moonlight client does not report one.";
    };

    linger = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable systemd lingering for cfg.user so Sunshine can run without an active Plasma login.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.groups.${inputGroup} = {};
    users.users.${cfg.user} = {
      extraGroups = [inputGroup];
      linger = lib.mkIf cfg.linger (lib.mkDefault true);
    };

    services.udev.packages = [inputUdevRules];

    # Dedicated PipeWire virtual sinks matching Sunshine's hardcoded Linux sink names
    # (stereo, 5.1, 7.1) with priority 0 so Plasma never auto-selects them.
    services.pipewire.extraConfig.pipewire."99-sunshine-sink" = let
      mkNullSink = name: description: channels: position: {
        factory = "adapter";
        args = {
          "factory.name" = "support.null-audio-sink";
          "node.name" = name;
          "node.description" = description;
          "media.class" = "Audio/Sink";
          "audio.channels" = channels;
          "audio.position" = position;
          "monitor.channel-volumes" = true;
          "monitor.passthrough" = true;
          "priority.session" = 0;
          "priority.driver" = 0;
        };
      };
    in {
      "context.objects" = [
        (mkNullSink "sink-sunshine-stereo" "Sunshine Stereo" 2 ["FL" "FR"])
        (mkNullSink "sink-sunshine-surround51" "Sunshine Surround 5.1" 6 ["FL" "FR" "FC" "LFE" "RL" "RR"])
        (mkNullSink "sink-sunshine-surround71" "Sunshine Surround 7.1" 8 ["FL" "FR" "FC" "LFE" "RL" "RR" "SL" "SR"])
      ];
    };

    services.sunshine = {
      enable = true;
      openFirewall = lib.mkDefault true;
      settings =
        {
          address_family = "both";
          csrf_allowed_origins = csrfAllowedOrigins;
          capture = "wlr";
          # The Vulkan encoder sends black frames on Mesa 26.3:
          # https://github.com/SunshineStream/Sunshine/pull/6156
          encoder = "vaapi";
          system_tray = "disabled";
        }
        // lib.optionalAttrs useDgpu {
          adapter_name = dgpuRenderNode;
        };

      applications = {
        env = {
          PATH = "$(PATH):$(HOME)/.local/bin";
        };
        apps = [
          {
            name = "Steam Big Picture";
            image-path = "steam.png";
            cmd = "${sunshineSession}/bin/sunshine-session wait";
            prep-cmd = [
              {
                do = "${sunshineSession}/bin/sunshine-session start";
                undo = "${sunshineSession}/bin/sunshine-session stop";
              }
            ];
          }
        ];
      };
    };

    # Decouple Sunshine from Plasma (graphical-session.target) and keep the lightweight
    # iGPU placeholder compositor running while idle so Sunshine's startup and pre-launch
    # display probes always succeed without holding any dGPU handles.
    systemd.user.services.sunshine = {
      wantedBy = lib.mkForce ["default.target"];
      partOf = lib.mkForce [];
      wants = lib.mkForce ["pipewire.service" "pipewire-pulse.service" "wireplumber.service" "sunshine-idle-wayland.service"];
      after = lib.mkForce ["pipewire.service" "pipewire-pulse.service" "wireplumber.service" "sunshine-idle-wayland.service"];
      serviceConfig = {
        ExecStart = lib.mkForce "${sunshineLaunch}/bin/sunshine-launch";
      };
    };

    systemd.user.services.sunshine-idle-wayland = {
      description = "Idle headless Wayland placeholder for Sunshine (iGPU)";
      serviceConfig = {
        Type = "simple";
        ExecStart = "${idleRunner}/bin/sunshine-idle-runner";
        Restart = "on-failure";
        RestartSec = "2s";
        KillMode = "control-group";
      };
    };

    # Contained headless Wayland (labwc) + Steam Big Picture session.
    # Started on demand by sunshine-session and stopped completely on disconnect
    # so all dGPU handles are released immediately.
    systemd.user.services.sunshine-headless = {
      description = "Headless Wayland (labwc) session for Sunshine Steam Big Picture";
      after = ["pipewire.service" "wireplumber.service"];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${headlessRunner}/bin/sunshine-headless-runner";
        KillMode = "control-group";
        TimeoutStopSec = "15s";
      };
    };

    # services.sunshine enables Avahi for mDNS discovery; disable systemd-resolved's
    # mDNS responder so they do not collide on <hostname>.local.
    services.resolved.settings.Resolve.MulticastDNS = lib.mkIf config.services.avahi.enable (lib.mkDefault false);
  };
}
