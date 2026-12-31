{pkgs, ...}: {
  services.cradle = {
    enable = true;
    buildGuestKernel = true;
    dataset = "chariot/cradle";
    proxy = {
      openFirewall = true;
      domain = "cradle.internal";
      localCA = {
        enable = true;
      };
    };
  };

  users.users.aurelia.extraGroups = ["cradle"];

  networking.nftables.flushRuleset = false;

  # Resolve cradle.internal via /etc/hosts even with no network or DNS.
  networking.hosts."127.0.0.1" = ["cradle.internal"];

  # /etc/hosts cannot match wildcards, so run a loopback-only dnsmasq for
  # *.cradle.internal (e.g. <port>.<box>.cradle.internal) and route only that
  # domain through systemd-resolved without touching Wi-Fi or Tailscale DNS.
  services.dnsmasq = {
    enable = true;
    resolveLocalQueries = false;
    settings = {
      listen-address = "127.0.0.54";
      bind-interfaces = true;
      no-resolv = true;
      no-hosts = true;
      address = ["/cradle.internal/127.0.0.1"];
    };
  };

  networking.networkmanager.unmanaged = ["interface-name:cradle-dns"];

  systemd.services.cradle-internal-dns = {
    description = "Route *.cradle.internal DNS to local dnsmasq";
    after = ["dnsmasq.service" "systemd-resolved.service"];
    requires = ["dnsmasq.service" "systemd-resolved.service"];
    wantedBy = ["multi-user.target"];
    path = [pkgs.iproute2 pkgs.systemd];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ip link show cradle-dns >/dev/null 2>&1 || ip link add cradle-dns type dummy
      ip link set cradle-dns up
      resolvectl dns cradle-dns 127.0.0.54
      resolvectl domain cradle-dns '~cradle.internal'
      resolvectl default-route cradle-dns no
    '';
    preStop = ''
      resolvectl revert cradle-dns || true
      ip link del cradle-dns || true
    '';
  };
}
