{
  pkgs,
  lib,
  config,
  ...
}: {
  options.universe.desktop-plasma.enable = with lib; mkEnableOption "Enable KDE Plasma desktop environment";

  config = lib.mkIf config.universe.desktop-plasma.enable {
    # Enable desktop-base by default when plasma is enabled
    universe.desktop-base.enable = lib.mkDefault true;

    services.desktopManager.plasma6.enable = true;
    services.displayManager = {
      defaultSession = lib.mkDefault "plasma";
      sddm = {
        enable = lib.mkDefault true;
        wayland.enable = lib.mkDefault true;
      };
    };

    # Use KWallet (ksecretd) as the sole Secret Service provider on Plasma.
    services.gnome.gnome-keyring.enable = false;
    programs.seahorse.enable = false;
    programs.ssh.startAgent = true;
    programs.ssh.askPassword = "${pkgs.kdePackages.ksshaskpass}/bin/ksshaskpass";
    systemd.user.services.ssh-agent.serviceConfig.ExecStartPost =
      "-${config.systemd.package}/bin/systemctl --user set-environment SSH_AUTH_SOCK=%t/ssh-agent";
    xdg.portal.config.common."org.freedesktop.impl.portal.Secret" = ["kwallet"];
    services.dbus.packages = [
      (pkgs.writeTextFile {
        name = "ksecretd-dbus-service";
        destination = "/share/dbus-1/services/org.freedesktop.secrets.service";
        text = ''
          [D-BUS Service]
          Name=org.freedesktop.secrets
          Exec=${pkgs.kdePackages.kwallet}/bin/ksecretd
        '';
      })
    ];

    environment.plasma6.excludePackages = with pkgs.kdePackages; [
      elisa
      kdepim-runtime
      oxygen
      plasma-browser-integration
    ];

    environment.systemPackages = with pkgs; [
      qt6.qtimageformats

      kdePackages.filelight
      kdePackages.kdeconnect-kde
      kdePackages.kio
      kdePackages.krfb
      kdePackages.partitionmanager
      kdePackages.plasma-thunderbolt
      kdePackages.plasma-vault
      kdePackages.powerdevil
      kdePackages.krecorder
      kdePackages.kio-fuse

      kdePackages.qtstyleplugin-kvantum

      # required for system info
      clinfo
      mesa-demos
      vulkan-tools
    ];

    programs.kdeconnect.enable = true;
    networking.firewall = rec {
      allowedTCPPortRanges = [
        {
          from = 1714;
          to = 1764;
        }
      ];
      allowedUDPPortRanges = allowedTCPPortRanges;
    };
  };
}
