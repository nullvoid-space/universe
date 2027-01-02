{
  pkgs,
  constants,
  ...
}: let
  # Shared between initrd (for remote ZFS unlock) and stage 2.
  lanNetdevs = {
    "20-eno1.30" = {
      netdevConfig = {
        Name = "eno1.30";
        Kind = "vlan";
      };
      vlanConfig.Id = 30;
    };
  };

  lanNetworks = {
    "10-eno1" = {
      matchConfig.Name = "eno1";
      vlan = ["eno1.30"];
      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = false;
        LinkLocalAddressing = "no";
        LLMNR = false;
        MulticastDNS = false;
      };
      linkConfig.RequiredForOnline = "carrier";
    };

    "20-eno1.30" = {
      matchConfig.Name = "eno1.30";
      networkConfig = {
        DHCP = "no";
        IPv6AcceptRA = true;
      };
      address = [
        "192.168.3.86/24"
      ];
      routes = [
        {
          Gateway = "192.168.3.1";
        }
      ];
      dns = [
        "192.168.3.1"
      ];
      domains = [
        "internal"
      ];
      linkConfig.RequiredForOnline = "routable";
    };
  };
in {
  imports = [
    ../_mixins/browsers.nix
    ../_mixins/containers.nix
    ../_mixins/ld.nix
    ../_mixins/mounts.nix

    ../_mixins/user-aurelia.nix

    ./cradle.nix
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

  # Remote ZFS unlock over SSH in initrd (port 2222 to avoid host key conflicts with stage 2)
  boot.initrd = {
    availableKernelModules = ["igc"];
    kernelModules = ["8021q"];
    network.ssh = {
      enable = true;
      port = 2222;
      hostKeys = ["/etc/secrets/initrd/ssh_host_ed25519_key"];
      authorizedKeys = constants.sshKeys.aurelia;
    };
    systemd = {
      network = {
        enable = true;
        netdevs = lanNetdevs;
        networks = lanNetworks;
      };
      contents."/etc/profile".text = ''
        if [ -t 0 ]; then
          systemd-tty-ask-password-agent --watch
        fi
      '';
    };
  };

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
    amdgpu = {
      enable = true;
      rocm = true;
    };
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
      usbControllerPciAddresses = [
        "0000:6e:00.4" # Rear USB 3.2 Gen 2 10G (3rd from left, top row; solo IOMMU group 28)
      ];
    };
    sunshine = {
      enable = true;
      user = "aurelia";
      webUiHosts = [
        "192.168.3.86"
        "100.126.133.73"
        "nuisance.atlas-ide.ts.net"
        "[fd7a:115c:a1e0::3d29:854a]"
      ];
    };
  };

  programs.claude-desktop.enable = true;

  environment.systemPackages = with pkgs; [
    (blender.override {
      rocmSupport = true;
    })
    godot
    insync
    (llama-cpp.override {
      rocmSupport = true;
      rocmGpuTargets = ["gfx1100"];
      vulkanSupport = true;
    })
    (let
      llamaConvertPython = python3.withPackages (ps:
        with ps; [
          gguf
          numpy
          protobuf
          pyyaml
          safetensors
          sentencepiece
          torch
          transformers
        ]);
      mkLlamaConvert = name:
        writeShellScriptBin name ''
          export PYTHONPATH="${llama-cpp.src}/gguf-py''${PYTHONPATH:+:$PYTHONPATH}"
          exec ${llamaConvertPython}/bin/python3 "${llama-cpp.src}/${name}" "$@"
        '';
    in
      symlinkJoin {
        name = "llama-cpp-convert-tools";
        paths = [
          (mkLlamaConvert "convert_hf_to_gguf.py")
          (mkLlamaConvert "convert_lora_to_gguf.py")
          (mkLlamaConvert "convert_llama_ggml_to_gguf.py")
        ];
      })
  ];

  # Network
  networking = {
    hostId = "2d9b2b0e";
    hostName = "nuisance";
    domain = "internal";
    # universe.base turns NetworkManager on by default.
    networkmanager.enable = false;
    useDHCP = false;
    useNetworkd = true;
  };

  systemd.network = {
    enable = true;

    netdevs = lanNetdevs;

    networks =
      lanNetworks
      // {
        # systemd-networkd must not manage podman bridges or it will down them
        "99-podman" = {
          matchConfig.Name = "podman*";
          linkConfig.Unmanaged = true;
        };
      };
  };

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "26.05"; # Did you read the comment?
}
