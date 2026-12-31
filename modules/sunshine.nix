{
  lib,
  config,
  ...
}: let
  cfg = config.universe.sunshine;

  webUiPort = 47990;

  defaultWebUiHosts =
    [
      config.networking.hostName
      "${config.networking.hostName}.local"
    ]
    ++ lib.optional (config.networking.domain != null && config.networking.domain != "") "${config.networking.hostName}.${config.networking.domain}";

  csrfAllowedOrigins = lib.concatMapStringsSep "," (
    host: "https://${host}:${toString webUiPort},https://${host}"
  ) (lib.unique (defaultWebUiHosts ++ cfg.webUiHosts));
in {
  options.universe.sunshine = {
    enable = lib.mkEnableOption "Sunshine game streaming server";

    webUiHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["192.168.3.86" "100.126.133.73" "nuisance.atlas-ide.ts.net"];
      description = "Additional hostnames or IPs allowed for Sunshine Web UI CSRF origin checks (in addition to networking.hostName, .local, and networking.domain).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.sunshine = {
      enable = true;
      openFirewall = lib.mkDefault true;
      settings =
        {
          address_family = "both";
          csrf_allowed_origins = csrfAllowedOrigins;
          # The Vulkan encoder sends black frames on Mesa 26.3:
          # https://github.com/SunshineStream/Sunshine/pull/6156
          encoder = "vaapi";
        }
        // lib.optionalAttrs config.universe.desktop-plasma.enable {
          capture = "kwin";
        };
    };

    # services.sunshine enables Avahi for mDNS discovery; disable systemd-resolved's
    # mDNS responder so they do not collide on <hostname>.local.
    services.resolved.settings.Resolve.MulticastDNS = lib.mkIf config.services.avahi.enable (lib.mkDefault false);
  };
}
