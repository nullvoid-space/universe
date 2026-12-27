{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.universe.dgpu-isolate;

  pciTag = addr: builtins.replaceStrings [":" "."] ["_" "_"] addr;
  dgpuPciTag = pciTag cfg.dgpuPciAddress;
  igpuCardPath = "/dev/dri/igpu-card";

  launchGroup = "${cfg.group}-launch";
  helperName = "${cfg.wrapperName}-exec";

  helperSrc = pkgs.writeText "${helperName}.c" ''
    #define _GNU_SOURCE
    #include <errno.h>
    #include <grp.h>
    #include <linux/capability.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/prctl.h>
    #include <sys/syscall.h>
    #include <unistd.h>

    #ifndef DGPU_GROUP
    #error "DGPU_GROUP must be defined"
    #endif

    static const char *const restored_vars[] = {
        "LD_PRELOAD",
        "LD_LIBRARY_PATH",
        "LD_AUDIT",
        "LD_DEBUG",
        "LD_DEBUG_OUTPUT",
        "LD_DYNAMIC_WEAK",
        "LD_ORIGIN_PATH",
        "LD_PROFILE",
        "LD_SHOW_AUXV",
        "LD_USE_LOAD_BIAS",
        "GCONV_PATH",
        "GETCONF_DIR",
        "HOSTALIASES",
        "LOCALDOMAIN",
        "LOCPATH",
        "MALLOC_TRACE",
        "NIS_PATH",
        "NLSPATH",
        "RESOLV_HOST_CONF",
        "RES_OPTIONS",
        "TMPDIR",
        "TZDIR",
    };

    static int drop_all_caps(void) {
        if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0, 0, 0) != 0) {
            perror("${helperName}: prctl(PR_CAP_AMBIENT_CLEAR_ALL)");
            return -1;
        }

        struct __user_cap_header_struct hdr = {
            .version = _LINUX_CAPABILITY_VERSION_3,
            .pid = 0,
        };
        struct __user_cap_data_struct data[2];
        memset(data, 0, sizeof(data));

        if (syscall(SYS_capset, &hdr, data) != 0) {
            perror("${helperName}: capset");
            return -1;
        }
        return 0;
    }

    static void restore_saved_env(void) {
        const char *prefix = "_WITH_DGPU_SAVED_";
        size_t prefix_len = strlen(prefix);
        size_t count = sizeof(restored_vars) / sizeof(restored_vars[0]);

        for (size_t i = 0; i < count; i++) {
            const char *name = restored_vars[i];
            char key[64];
            if (prefix_len + strlen(name) + 1 > sizeof(key)) {
                continue;
            }
            snprintf(key, sizeof(key), "%s%s", prefix, name);
            const char *val = getenv(key);
            if (val != NULL) {
                if (setenv(name, val, 1) != 0) {
                    perror("${helperName}: setenv");
                    _exit(126);
                }
                unsetenv(key);
            }
        }
    }

    int main(int argc, char **argv) {
        if (argc < 2) {
            fprintf(stderr, "usage: ${helperName} <command> [args...]\n");
            return 2;
        }

        errno = 0;
        struct group *gr = getgrnam(DGPU_GROUP);
        if (gr == NULL) {
            fprintf(stderr, "${helperName}: group '%s' not found\n", DGPU_GROUP);
            return 126;
        }
        gid_t target_gid = gr->gr_gid;

        int ngroups = getgroups(0, NULL);
        if (ngroups < 0) {
            perror("${helperName}: getgroups(0)");
            return 126;
        }

        gid_t *groups = calloc((size_t)ngroups + 1, sizeof(gid_t));
        if (groups == NULL) {
            perror("${helperName}: calloc");
            return 126;
        }

        if (ngroups > 0 && getgroups(ngroups, groups) < 0) {
            perror("${helperName}: getgroups");
            free(groups);
            return 126;
        }

        int have_gid = (getgid() == target_gid || getegid() == target_gid);
        for (int i = 0; i < ngroups && !have_gid; i++) {
            if (groups[i] == target_gid) {
                have_gid = 1;
            }
        }

        if (!have_gid) {
            groups[ngroups++] = target_gid;
            if (setgroups((size_t)ngroups, groups) != 0) {
                perror("${helperName}: setgroups");
                free(groups);
                return 126;
            }
        }
        free(groups);

        if (getuid() != 0 && drop_all_caps() != 0) {
            return 126;
        }

        restore_saved_env();

        execvp(argv[1], &argv[1]);
        fprintf(stderr, "${helperName}: failed to exec '%s': %s\n", argv[1], strerror(errno));
        return errno == ENOENT ? 127 : 126;
    }
  '';

  helperPkg =
    pkgs.runCommand helperName {
      nativeBuildInputs = [pkgs.stdenv.cc];
    } ''
      mkdir -p "$out/bin"
      "$CC" -Wall -Wextra -Werror -O2 \
        -DDGPU_GROUP=\"${cfg.group}\" \
        -o "$out/bin/${helperName}" \
        ${helperSrc}
    '';

  applyEnvName = "${cfg.wrapperName}-apply-env";

  applyEnvSrc = pkgs.writeText "${applyEnvName}.c" ''
    #define _GNU_SOURCE
    #include <errno.h>
    #include <fcntl.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/stat.h>
    #include <unistd.h>

    int main(int argc, char **argv) {
        if (argc < 3) {
            fprintf(stderr, "usage: ${applyEnvName} <env-file> <command> [args...]\n");
            return 2;
        }

        const char *env_path = argv[1];
        int fd = open(env_path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) {
            perror("${applyEnvName}: open");
            return 126;
        }

        struct stat st;
        if (fstat(fd, &st) != 0) {
            perror("${applyEnvName}: fstat");
            close(fd);
            return 126;
        }

        size_t size = (size_t)st.st_size;
        char *buf = malloc(size + 1);
        if (buf == NULL) {
            perror("${applyEnvName}: malloc");
            close(fd);
            return 126;
        }

        size_t off = 0;
        while (off < size) {
            ssize_t n = read(fd, buf + off, size - off);
            if (n < 0) {
                if (errno == EINTR) continue;
                perror("${applyEnvName}: read");
                free(buf);
                close(fd);
                return 126;
            }
            if (n == 0) break;
            off += (size_t)n;
        }
        buf[off] = '\0';
        close(fd);
        unlink(env_path);

        if (clearenv() != 0) {
            perror("${applyEnvName}: clearenv");
            free(buf);
            return 126;
        }

        size_t pos = 0;
        while (pos < off) {
            char *entry = buf + pos;
            size_t len = strlen(entry);
            pos += len + 1;
            if (len == 0) continue;

            char *eq = strchr(entry, '=');
            if (eq == NULL) continue;
            *eq = '\0';
            if (setenv(entry, eq + 1, 1) != 0) {
                perror("${applyEnvName}: setenv");
                free(buf);
                return 126;
            }
        }
        free(buf);

        if (setenv("DRI_PRIME", "pci-${dgpuPciTag}", 1) != 0) {
            perror("${applyEnvName}: setenv(DRI_PRIME)");
            return 126;
        }
        ${lib.optionalString (cfg.dgpuVulkanDevice != null) ''
      if (setenv("MESA_VK_DEVICE_SELECT", "${cfg.dgpuVulkanDevice}", 1) != 0) {
          perror("${applyEnvName}: setenv(MESA_VK_DEVICE_SELECT)");
          return 126;
      }
    ''}

        execvp(argv[2], &argv[2]);
        fprintf(stderr, "${applyEnvName}: failed to exec '%s': %s\n", argv[2], strerror(errno));
        return errno == ENOENT ? 127 : 126;
    }
  '';

  applyEnvPkg =
    pkgs.runCommand applyEnvName {
      nativeBuildInputs = [pkgs.stdenv.cc];
    } ''
      mkdir -p "$out/bin"
      "$CC" -Wall -Wextra -Werror -O2 \
        -o "$out/bin/${applyEnvName}" \
        ${applyEnvSrc}
    '';

  hostEnterPkg = pkgs.writeShellApplication {
    name = "${cfg.wrapperName}-enter";
    runtimeInputs = [pkgs.coreutils];
    text = ''
      env_file="$1"
      in_steam_fhs="$2"
      shift 2

      if [ "$in_steam_fhs" = "1" ] && [ -x /run/current-system/sw/bin/steam-run ]; then
        exec /run/current-system/sw/bin/steam-run "${applyEnvPkg}/bin/${applyEnvName}" "$env_file" "$@"
      fi

      exec "${applyEnvPkg}/bin/${applyEnvName}" "$env_file" "$@"
    '';
  };

  wrapperPkg = pkgs.writeShellApplication {
    name = cfg.wrapperName;
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.gawk
      pkgs.getent
      pkgs.libnotify
    ];
    text = ''
      if [ "$#" -eq 0 ]; then
        echo "usage: ${cfg.wrapperName} <command> [args...]" >&2
        exit 2
      fi

      sys_dev="/sys/bus/pci/devices/${cfg.dgpuPciAddress}"
      render_node="/dev/dri/by-path/pci-${cfg.dgpuPciAddress}-render"
      drv="absent"
      if [ -e "$sys_dev" ]; then
        if [ -L "$sys_dev/driver" ]; then
          drv="$(basename "$(readlink "$sys_dev/driver")")"
        else
          drv="unbound"
        fi
      fi
      if [ "$drv" = "absent" ] || [ "$drv" = "unbound" ] || [ "$drv" = "vfio-pci" ] || { [ -d /dev/dri/by-path ] && [ ! -e "$render_node" ]; }; then
        echo "${cfg.wrapperName}: dGPU ${cfg.dgpuPciAddress} is unavailable (driver=$drv, render node missing)." >&2
        if [ -n "''${DBUS_SESSION_BUS_ADDRESS:-}" ]; then
          notify-send -u critical -a "${cfg.wrapperName}" \
            "dGPU unavailable" \
            "PCI ${cfg.dgpuPciAddress} is currently $drv (is a VM still holding it?)" >/dev/null 2>&1 || true
        fi
        exit 1
      fi

      export DRI_PRIME="pci-${dgpuPciTag}"
      ${lib.optionalString (cfg.dgpuVulkanDevice != null) ''
        export MESA_VK_DEVICE_SELECT="${cfg.dgpuVulkanDevice}"
      ''}

      if [ "$(id -u)" -eq 0 ]; then
        exec "$@"
      fi

      dgpu_gid="$(getent group "${cfg.group}" | cut -d: -f3 || true)"
      if [ -n "$dgpu_gid" ]; then
        read -ra current_gids < <(id -G)
        for gid in "''${current_gids[@]}"; do
          if [ "$gid" = "$dgpu_gid" ]; then
            exec "$@"
          fi
        done
      fi

      # Inside a NoNewPrivs sandbox (such as Steam's bwrap FHS environment),
      # file capabilities on the helper are ignored by the kernel. Bounce out
      # via systemd-run --user so the helper runs with NoNewPrivs=0, then
      # re-enter steam-run with the dgpu group inherited.
      no_new_privs="$(awk '/^NoNewPrivs:/ { print $2 }' /proc/self/status)"
      if [ "$no_new_privs" = "1" ]; then
        in_steam_fhs=0
        if [ -L /init ] && [[ "$(readlink /init)" == *steam*-init ]]; then
          in_steam_fhs=1
        fi

        env_dir="''${XDG_RUNTIME_DIR:-$HOME/.cache}"
        mkdir -p "$env_dir"
        env_file="$(umask 077 && mktemp "$env_dir/with-dgpu-env.XXXXXX")"
        env -0 > "$env_file"

        unit="${cfg.wrapperName}-$$-$(date +%s%N)"
        # shellcheck disable=SC2329
        cleanup() {
          rm -f "$env_file"
        }
        # shellcheck disable=SC2329
        on_signal() {
          systemctl --user stop "$unit" >/dev/null 2>&1 || true
          cleanup
          exit 143
        }
        trap cleanup EXIT
        trap on_signal TERM INT HUP

        systemd-run --user --quiet --pipe --wait --collect \
          --unit="$unit" \
          --working-directory="$PWD" \
          --property=KillMode=control-group \
          "/run/wrappers/bin/${helperName}" \
          "${hostEnterPkg}/bin/${cfg.wrapperName}-enter" \
          "$env_file" "$in_steam_fhs" "$@" &
        child=$!

        rc=0
        wait "$child" || rc=$?
        exit "$rc"
      fi

      # Preserve AT_SECURE-stripped variables (e.g. LD_PRELOAD and
      # LD_LIBRARY_PATH) across the capability-bearing helper. The helper drops
      # all capabilities before restoring them and exec'ing the target command.
      for var in \
        LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT LD_DEBUG LD_DEBUG_OUTPUT \
        LD_DYNAMIC_WEAK LD_ORIGIN_PATH LD_PROFILE LD_SHOW_AUXV LD_USE_LOAD_BIAS \
        GCONV_PATH GETCONF_DIR HOSTALIASES LOCALDOMAIN LOCPATH MALLOC_TRACE \
        NIS_PATH NLSPATH RESOLV_HOST_CONF RES_OPTIONS TMPDIR TZDIR; do
        if [[ -v $var ]]; then
          export "_WITH_DGPU_SAVED_''${var}=''${!var}"
        fi
      done

      exec "/run/wrappers/bin/${helperName}" "$@"
    '';
  };

  statusPkg = pkgs.writeShellApplication {
    name = "dgpu-status";
    runtimeInputs = [
      pkgs.acl
      pkgs.coreutils
      pkgs.psmisc
    ];
    text = ''
      show_pci() {
        local addr="$1"
        local label="$2"
        local sys="/sys/bus/pci/devices/$addr"
        if [ ! -e "$sys" ]; then
          echo "$label ($addr): not present on PCI bus"
          return
        fi
        local driver="none"
        if [ -L "$sys/driver" ]; then
          driver="$(basename "$(readlink "$sys/driver")")"
        fi
        local pm="unknown"
        if [ -r "$sys/power/runtime_status" ]; then
          pm="$(cat "$sys/power/runtime_status")"
        fi
        echo "$label ($addr): driver=$driver runtime_pm=$pm"
      }

      show_pci "${cfg.dgpuPciAddress}" "dGPU"
      ${lib.optionalString (cfg.dgpuAudioPciAddress != null) ''
        show_pci "${cfg.dgpuAudioPciAddress}" "dGPU audio"
      ''}
      show_pci "${cfg.igpuPciAddress}" "iGPU"

      echo
      echo "Device nodes:"
      nodes=(
        "/dev/dri/by-path/pci-${cfg.dgpuPciAddress}-card"
        "/dev/dri/by-path/pci-${cfg.dgpuPciAddress}-render"
        ${lib.optionalString cfg.isolateKfd ''"/dev/kfd"''}
      )
      existing=()
      for node in "''${nodes[@]}"; do
        if [ -e "$node" ]; then
          resolved="$(readlink -f "$node")"
          existing+=("$resolved")
          ls -l "$resolved"
          acl="$(getfacl -p "$resolved" 2>/dev/null | grep -E '^user:[^:]+:' || true)"
          if [ -n "$acl" ]; then
            echo "  WARNING: extra ACLs on $resolved: $acl"
          fi
        else
          echo "  (absent) $node"
        fi
      done

      echo
      echo "Open handles:"
      if [ "''${#existing[@]}" -eq 0 ]; then
        echo "  no device nodes present"
      elif ! fuser -v "''${existing[@]}"; then
        echo "  none (idle)"
      fi
    '';
  };

  # Numbered 72-* so it runs after 60-drm.rules, 70-uaccess.rules, and
  # 71-seat.rules, and BEFORE 73-seat-late.rules executes RUN{builtin}+="uaccess".
  udevRulesPkg = pkgs.writeTextFile {
    name = "dgpu-isolate-udev-rules";
    destination = "/lib/udev/rules.d/72-dgpu-isolate.rules";
    text = ''
      # Colon-free persistent symlink for KWIN_DRM_DEVICES (which splits on ':').
      ACTION!="remove", SUBSYSTEM=="drm", KERNEL=="card[0-9]*", SUBSYSTEMS=="pci", KERNELS=="${cfg.igpuPciAddress}", \
        SYMLINK+="dri/igpu-card"

      # Isolate discrete GPU (${cfg.dgpuPciAddress}) behind group '${cfg.group}'.
      ACTION!="remove", SUBSYSTEM=="drm", KERNEL=="card[0-9]*", SUBSYSTEMS=="pci", KERNELS=="${cfg.dgpuPciAddress}", \
        TAG-="seat", TAG-="master-of-seat", TAG-="uaccess", ENV{ID_FOR_SEAT}="", \
        GROUP="${cfg.group}", MODE="0660"

      ACTION!="remove", SUBSYSTEM=="drm", KERNEL=="renderD[0-9]*", SUBSYSTEMS=="pci", KERNELS=="${cfg.dgpuPciAddress}", \
        TAG-="uaccess", GROUP="${cfg.group}", MODE="0660"

      ACTION!="remove", SUBSYSTEM=="graphics", KERNEL=="fb[0-9]*", SUBSYSTEMS=="pci", KERNELS=="${cfg.dgpuPciAddress}", \
        TAG-="seat", TAG-="master-of-seat", TAG-="uaccess", ENV{ID_FOR_SEAT}="", \
        GROUP="${cfg.group}", MODE="0660"
      ${lib.optionalString cfg.isolateKfd ''

        ACTION!="remove", SUBSYSTEM=="kfd", TAG-="uaccess", GROUP="${cfg.group}", MODE="0660"
      ''}
    '';
  };

  usersInDgpuGroup = lib.attrNames (
    lib.filterAttrs (
      _name: user:
        user.group == cfg.group || lib.elem cfg.group user.extraGroups
    )
    config.users.users
  );
in {
  options.universe.dgpu-isolate = {
    enable = lib.mkEnableOption "Hide the discrete GPU from the desktop by default and opt-in per process via with-dgpu";

    igpuPciAddress = lib.mkOption {
      type = lib.types.str;
      example = "0000:6e:00.0";
      description = "PCI address of the integrated/primary GPU that drives the desktop compositor.";
    };

    dgpuPciAddress = lib.mkOption {
      type = lib.types.str;
      example = "0000:03:00.0";
      description = "PCI address of the discrete GPU to isolate behind the dedicated dGPU group.";
    };

    dgpuAudioPciAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "0000:03:00.1";
      description = "Optional PCI address of the discrete GPU's HDMI/DP audio function to disable in WirePlumber.";
    };

    dgpuVulkanDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "1002:744c!";
      description = "Value exported as MESA_VK_DEVICE_SELECT by the wrapper (e.g. '1002:744c!').";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "dgpu";
      description = "Group owning the isolated dGPU device nodes. Normal users must not be members of this group.";
    };

    allowedUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["aurelia"];
      description = "Users permitted to invoke the dGPU launcher wrapper.";
    };

    isolateKfd = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Also restrict /dev/kfd (AMD ROCm compute node) to the isolated dGPU group.";
    };

    wrapperName = lib.mkOption {
      type = lib.types.str;
      default = "with-dgpu";
      description = "Name of the launcher command installed on PATH.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = usersInDgpuGroup == [];
        message = "universe.dgpu-isolate: users [${lib.concatStringsSep ", " usersInDgpuGroup}] must not be members of '${cfg.group}'; add them to universe.dgpu-isolate.allowedUsers instead.";
      }
      {
        assertion = cfg.igpuPciAddress != cfg.dgpuPciAddress;
        message = "universe.dgpu-isolate: igpuPciAddress and dgpuPciAddress must differ.";
      }
    ];

    users.groups = {
      ${cfg.group} = {};
      ${launchGroup}.members = cfg.allowedUsers;
    };

    services.udev.packages = [udevRulesPkg];

    # Pin KWin to the iGPU for both the display manager (SDDM) and user sessions.
    environment.sessionVariables.KWIN_DRM_DEVICES = igpuCardPath;
    systemd.services.display-manager.environment.KWIN_DRM_DEVICES = igpuCardPath;

    # Keep PipeWire/WirePlumber from opening the discrete GPU's HDMI/DP audio function.
    services.pipewire.wireplumber.extraConfig = lib.mkIf (cfg.dgpuAudioPciAddress != null) {
      "51-disable-dgpu-audio" = {
        "monitor.alsa.rules" = [
          {
            matches = [
              {
                "device.bus-path" = "pci-${cfg.dgpuAudioPciAddress}";
              }
            ];
            actions = {
              update-props = {
                "device.disabled" = true;
              };
            };
          }
        ];
      };
    };

    security.wrappers.${helperName} = {
      source = "${helperPkg}/bin/${helperName}";
      owner = "root";
      group = launchGroup;
      permissions = "u+rx,g+x,o-rwx";
      capabilities = "cap_setgid+ep";
    };

    environment.systemPackages = [
      wrapperPkg
      statusPkg
    ];
  };
}
