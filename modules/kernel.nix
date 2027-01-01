{
  pkgs,
  lib,
  config,
  ...
}: {
  options.universe.kernel = {
    enable =
      lib.mkEnableOption "Enable universe kernel configuration"
      // {
        default = false;
      };
    cachyos = lib.mkEnableOption "Enable CachyOS kernel with ZFS";
    pvm = lib.mkEnableOption "Enable PVM-enabled Linux 6.12 kernel with ZFS";
  };

  config = lib.mkIf config.universe.kernel.enable (lib.mkMerge [
    {
      boot.kernelPackages =
        if config.universe.kernel.cachyos
        then pkgs.linuxPackages_cachyos
        else if config.universe.kernel.pvm
        then pkgs.linuxPackagesFor pkgs.linux-pvm
        else pkgs.linuxPackages_6_18;
      boot.zfs.package =
        if config.universe.kernel.cachyos
        then pkgs.zfs_cachyos
        else pkgs.zfs_2_4;
      environment.systemPackages = with pkgs; [
        sanoid
      ];
    }
    (lib.mkIf config.universe.kernel.pvm {
      # PVM's switcher cannot run with host KPTI enabled.
      boot.kernelParams = ["pti=off" "nokaslr"];
      # Load kvm-pvm as the KVM vendor module instead of hardware VMX/SVM.
      boot.kernelModules = ["kvm-pvm"];
      boot.blacklistedKernelModules = [
        "kvm_intel"
        "kvm_amd"
      ];
    })
  ]);
}
