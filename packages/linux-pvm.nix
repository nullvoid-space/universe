{
  lib,
  fetchFromGitHub,
  kernelPatches,
  writeText,
}: {
  version = "6.12.33";
  modDirVersion = "6.12.33";
  extraMeta.branch = "6.12";

  src = fetchFromGitHub {
    owner = "virt-pvm";
    repo = "linux";
    rev = "32a6eea92b84e9a00edf3c2d6cc95c950804a93a";
    hash = "sha256-GGS/476/Lpv48XC9p4Rrthk99sMPO3sHfwztqMn6lkY=";
  };

  kernelPatches = [
    kernelPatches.bridge_stp_helper
    kernelPatches.request_key_helper
    {
      name = "libbpf-glibc-2.43-const-qualifiers";
      patch = writeText "libbpf-glibc-2.43-const-qualifiers.patch" ''
        --- a/tools/lib/bpf/Makefile
        +++ b/tools/lib/bpf/Makefile
        @@ -87,7 +87,7 @@
         # Append required CFLAGS
         override CFLAGS += -std=gnu89
         override CFLAGS += $(EXTRA_WARNINGS) -Wno-switch-enum
        -override CFLAGS += -Werror -Wall
        +override CFLAGS += -Werror -Wno-error=discarded-qualifiers -Wall
         override CFLAGS += $(INCLUDES)
         override CFLAGS += -fvisibility=hidden
         override CFLAGS += -D_LARGEFILE64_SOURCE -D_FILE_OFFSET_BITS=64
      '';
    }
  ];

  ignoreConfigErrors = true;

  structuredExtraConfig = with lib.kernel; {
    KVM = module;
    KVM_PVM = module;
    # Linux 6.12.33 passes -Z no-jump-tables, which newer rustc removed.
    RUST = lib.mkForce no;
    # Newer GCC emits additional warnings (e.g. format-truncation in i915) on 6.12.33.
    WERROR = lib.mkForce no;
  };
}
