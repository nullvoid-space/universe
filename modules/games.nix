{
  pkgs,
  lib,
  config,
  ...
}: {
  options.universe.games = {
    enable = lib.mkEnableOption "Enable gaming applications";
  };

  config = lib.mkIf config.universe.games.enable {
    environment.systemPackages =
      (with pkgs; [
        mangohud
        heroic
        steamtinkerlaunch
        umu-launcher
        xivlauncher
        lsfg-vk
        lsfg-vk-ui
      ])
      ++ lib.optional config.universe.dgpu-isolate.enable (
        lib.hiPrio (
          pkgs.runCommand "steam-desktop-with-dgpu" {} ''
            mkdir -p "$out/share/applications"
            sed "s|^Exec=steam |Exec=${config.universe.dgpu-isolate.wrapperName} steam |" \
              "${config.programs.steam.package}/share/applications/steam.desktop" \
              > "$out/share/applications/steam.desktop"
          ''
        )
      );
    system.userActivationScripts.steamtinkerlaunchCompatAdd.text = ''
      ${pkgs.steamtinkerlaunch}/bin/steamtinkerlaunch compat add
    '';
    hardware.xpadneo.enable = lib.mkDefault false;
    hardware.steam-hardware.enable = lib.mkDefault true;
    programs.gamemode.enable = lib.mkDefault true;

    programs.obs-studio = {
      enable = lib.mkDefault true;
      enableVirtualCamera = lib.mkDefault true;
      plugins = with pkgs.obs-studio-plugins; [
        looking-glass-obs
        obs-vaapi
        obs-vkcapture
        obs-gstreamer
        obs-pipewire-audio-capture
      ];
    };

    environment.sessionVariables = {
      MESA_SHADER_CACHE_MAX_SIZE = "10G";
    };

    programs.steam = {
      enable = lib.mkDefault true;
      protontricks.enable = lib.mkDefault true;
      localNetworkGameTransfers.openFirewall = lib.mkDefault true;
      gamescopeSession = {
        enable = lib.mkDefault true;
        args = lib.mkDefault [
          "--expose-wayland"
          "-e" # Enable steam integration
        ];
      };
      package = pkgs.steam.override {
        extraPkgs = pkgs':
          with pkgs'; [
            freetype
            fontconfig
          ];
      };
    };
  };
}
