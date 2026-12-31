# Uncompressed guest vmlinux for Cloud Hypervisor under PVM, built from the
# virt-pvm Linux 6.12 kernel source with cradle's required options plus
# CONFIG_PVM_GUEST (which requires CONFIG_X86_PIE, CONFIG_KVM_GUEST, and
# CONFIG_RANDOMIZE_BASE).
{
  lib,
  stdenv,
  bc,
  bison,
  flex,
  perl,
  elfutils,
  openssl,
  python3,
  src,
  version,
}: let
  needed =
    [
      "PCI"
      "VIRTIO_PCI"
      "VIRTIO_BLK"
      "VIRTIO_NET"
      "VIRTIO_BALLOON"
      "SERIAL_8250"
      "SERIAL_8250_CONSOLE"
      "IP_PNP"
      "BLK_DEV_INITRD"
      "VSOCKETS"
      "VIRTIO_VSOCKETS"
      "UNIX98_PTYS"
      "EXT4_FS"
      "DEVTMPFS"
      "DEVTMPFS_MOUNT"
      "TMPFS_POSIX_ACL"
      "TMPFS_XATTR"
      "AUTOFS_FS"
      "FHANDLE"
      "CGROUPS"
      "MEMCG"
      "BPF_SYSCALL"
      "CGROUP_BPF"
      # Namespaces and seccomp for Nix build sandbox, bubblewrap, rootless containers.
      "NAMESPACES"
      "USER_NS"
      "PID_NS"
      "NET_NS"
      "IPC_NS"
      "UTS_NS"
      "SECCOMP"
      "SECCOMP_FILTER"
      # Tailscale and other VPNs inside a box.
      "TUN"
      "IPV6"
      "IP_ADVANCED_ROUTER"
      "IP_MULTIPLE_TABLES"
      "IPV6_MULTIPLE_TABLES"
      "NETFILTER"
      "NETFILTER_ADVANCED"
      "NF_CONNTRACK"
      "NF_CONNTRACK_MARK"
      "NF_NAT"
      "NF_TABLES"
      "NF_TABLES_INET"
      "NF_TABLES_IPV4"
      "NF_TABLES_IPV6"
      "NFT_CT"
      "NFT_NAT"
      "NFT_MASQ"
      "NFT_COMPAT"
      "NETFILTER_XTABLES"
      "NETFILTER_XT_MARK"
      "NETFILTER_XT_CONNMARK"
      "NETFILTER_XT_NAT"
      "NETFILTER_XT_TARGET_MASQUERADE"
      "NETFILTER_XT_MATCH_COMMENT"
      "NETFILTER_XT_MATCH_CONNTRACK"
      "IP_NF_IPTABLES"
      "IP6_NF_IPTABLES"
      # Networking tools and /proc/config.gz.
      "VETH"
      "BRIDGE"
      "NF_TABLES_BRIDGE"
      "WIREGUARD"
      "DUMMY"
      "NFT_REJECT"
      "NFT_LOG"
      "NET_SCHED"
      "NET_SCH_NETEM"
      "IKCONFIG"
      "IKCONFIG_PROC"
      # Docker inside a box.
      "OVERLAY_FS"
      "BRIDGE_NETFILTER"
      "NETFILTER_XT_MATCH_ADDRTYPE"
    ]
    ++ lib.optionals stdenv.hostPlatform.isx86_64 [
      "PVH"
      "ACPI"
      "KVM_GUEST"
      "X86_PIE"
      "RANDOMIZE_BASE"
      "PVM_GUEST"
    ];
in
  stdenv.mkDerivation {
    pname = "cradle-pvm-guest-vmlinux";
    inherit src version;
    nativeBuildInputs = [
      bc
      bison
      flex
      perl
      elfutils
      openssl
      python3
    ];
    postPatch = "patchShebangs scripts";
    configurePhase = ''
      make defconfig kvm_guest.config
      scripts/config ${lib.concatMapStringsSep " " (o: "-e " + o) needed} -d DEBUG_INFO -e DEBUG_INFO_NONE -d KASAN -d WERROR -d DRM
      make olddefconfig
      for o in ${toString needed}; do
        grep -qx "CONFIG_$o=y" .config || { echo "CONFIG_$o didn't stick (missing dependency?)"; exit 1; }
      done
    '';
    buildPhase =
      if stdenv.hostPlatform.isAarch64
      then "make -j$NIX_BUILD_CORES Image"
      else "make -j$NIX_BUILD_CORES vmlinux";
    installPhase =
      if stdenv.hostPlatform.isAarch64
      then "cp arch/arm64/boot/Image $out"
      else "cp vmlinux $out";
    dontFixup = true;
  }
