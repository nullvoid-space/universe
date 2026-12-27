{
  config,
  lib,
  pkgs,
  ...
}: {
  services.cradle = {
    enable = true;
    dataset = "perimeter/cradle";
    guestKernel = pkgs.cradle-pvm-guest-kernel;
    proxy = {
      openFirewall = true;
      domain = "perimeter.nullvoid.space";
    };
  };

  security.acme.acceptTerms = true;

  environment.shellAliases.cyac = "cradle";
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "cyac" ''
      exec ${lib.getExe config.services.cradle.package} "$@"
    '')
  ];

  users.users.aurelia.extraGroups = ["cradle"];
}
