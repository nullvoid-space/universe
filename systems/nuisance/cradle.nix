{
  config,
  lib,
  pkgs,
  ...
}: {
  services.cradle = {
    enable = true;
    buildGuestKernel = true;
    dataset = "nuisance/cradle";
    proxy = {
      openFirewall = true;
      domain = "nuisance.internal";
      localCA = {
        enable = true;
      };
    };
  };

  environment.shellAliases.cyac = "cradle";
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "cyac" ''
      exec ${lib.getExe config.services.cradle.package} "$@"
    '')
  ];

  users.users.aurelia.extraGroups = ["cradle"];
}
