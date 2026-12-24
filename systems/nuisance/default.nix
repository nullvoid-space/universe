{pkgs, ...}: {
  imports = [
    ../_mixins/browsers.nix
    ../_mixins/containers.nix
    ../_mixins/ld.nix
    ../_mixins/mounts.nix

    ../_mixins/user-aurelia.nix

    ./hardware-config.nix
  ];

  # BOOT
  #########################################
  universe.boot = {
    enable = true;
    # Enable once sbctl keys are enrolled on the machine
    secureboot.enable = false;
  };
  boot.plymouth.enable = true;
  boot.tmp.cleanOnBoot = true;
  zramSwap.enable = true;

  boot.zfs.devNodes = "/dev/disk/by-id/";
  boot.zfs.forceImportRoot = false;

  universe = {
    kernel.enable = true;
    desktop-plasma.enable = true;
    dgpu-isolate = {
      enable = true;
      igpuPciAddress = "0000:6e:00.0";
      dgpuPciAddress = "0000:03:00.0";
      dgpuAudioPciAddress = "0000:03:00.1";
      dgpuVulkanDevice = "1002:744c!";
      allowedUsers = ["aurelia"];
    };
    amdgpu.enable = true;
    apps.enable = true;
    games.enable = true;
    libvirt.enable = true;
    win-vm = {
      enable = true;
      user = "aurelia";
      virtualNic = "none";
      usbHostdevs = [
        {
          vendor = "0x0bda";
          product = "0x8156";
        }
      ];
      unmanagedNetworkMacs = ["00:e0:4c:68:00:85"];
      gpuPciAddress = "0000:03:00.0";
      gpuAudioPciAddress = "0000:03:00.1";
      nvmePciAddresses = [
        "0000:07:00.0" # Crucial P3 2TB (Windows boot)
        "0000:04:00.0" # WD_BLACK SN850X 4TB (GIRLD)
      ];
    };
    sunshine = {
      enable = true;
      user = "aurelia";
    };
  };

  environment.systemPackages = with pkgs; [
    (llama-cpp.override {
      rocmSupport = true;
      vulkanSupport = true;
    })
  ];

  # Network
  networking = {
    hostId = "2d9b2b0e";
    hostName = "nuisance";
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?
}
