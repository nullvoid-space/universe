_final: prev: {
  llama-cpp = prev.llama-cpp.overrideAttrs (old: let
    src = prev.fetchFromGitHub {
      owner = "ggml-org";
      repo = "llama.cpp";
      tag = "b13614";
      hash = "sha256-sJEBvItynzXBXsxBuj9eC24kAxUB8O8VOoE3WqL813Q=";
    };
    hasVulkan = builtins.elem "-DGGML_VULKAN:BOOL=TRUE" old.cmakeFlags;
    shadercArchives = prev.lib.mapAttrs (_: prev.fetchurl) (
      prev.lib.importJSON "${src}/ggml/src/ggml-vulkan/cmake/shaderc/sources.json"
    );
    shadercSources = prev.runCommand "ggml-vulkan-shaderc-sources" {} ''
      unpack() {
        mkdir -p "$2"
        tar -xzf "$1" --strip-components=1 -C "$2"
      }
      unpack ${shadercArchives.shaderc} "$out"
      unpack ${shadercArchives.glslang} "$out/third_party/glslang"
      unpack ${shadercArchives.spirv-tools} "$out/third_party/spirv-tools"
      unpack ${shadercArchives.spirv-headers} "$out/third_party/spirv-headers"
    '';
  in {
    version = "b13614";
    inherit src;
    npmDepsHash = "sha256-DTRhawes52okfj8z8F5fhrU7KeAOUoxyAcb1xaaRyiw=";
    preConfigure = ''
      pushd ${old.npmRoot}
      LLAMA_BUILD_NUMBER=13614 npm run build
      popd
    '';
    cmakeFlags =
      (builtins.filter (
          flag:
            !(prev.lib.hasPrefix "-DLLAMA_BUILD_NUMBER" flag)
            && !(prev.lib.hasPrefix "-DLLAMA_BUILD_COMMIT" flag)
        )
        old.cmakeFlags)
      ++ [
        (prev.lib.cmakeFeature "LLAMA_BUILD_NUMBER" "13614")
        (prev.lib.cmakeFeature "LLAMA_BUILD_COMMIT" "de66854")
      ]
      ++ prev.lib.optionals hasVulkan [
        (prev.lib.cmakeFeature "GGML_VULKAN_SHADERC_SOURCE_DIR" "${shadercSources}")
      ];
  });

  # insync-pkg ships a detached QtWebEngineProcess.debug ELF that trips autoPatchelfHook
  # ("patchelf: data offset extends past file end"). Strip it before fixupPhase.
  insync = prev.insync.override {
    stdenvNoCC =
      prev.stdenvNoCC
      // {
        mkDerivation = args:
          (prev.stdenvNoCC.mkDerivation args).overrideAttrs (old: {
            postInstall = ''
              ${old.postInstall or ""}
              rm -f "$out/lib/insync/PySide2/Qt/libexec/QtWebEngineProcess.debug"
            '';
          });
      };
  };
}
