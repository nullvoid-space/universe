{
  lib,
  pkgs,
  osConfig ? {},
  ...
}: let
  rocmSupport = osConfig.universe.amdgpu.rocm or false;
in {
  imports = [
    #./creative.nix
    ./flatpak.nix
    ./zed.nix
  ];

  home.packages = with pkgs; [
    (discord.override {
      # OpenASAR breaks on Discord 1.0.x (Phoenix localModulesRoot loader).
      withOpenASAR = false;
      withVencord = true;
    })

    (
      if rocmSupport
      then blender.override {rocmSupport = true;}
      else blender
    )
    cryptsetup
    curl
    dig
    easyeffects
    eden
    ffmpeg
    file
    fish
    foliate
    ghostty
    git
    gnugrep
    gnumake
    gnupg
    gnused
    godot
    gparted
    htop
    insync
    keepassxc
    llvm
    moonlight-qt
    ocs-url
    openssl
    python3
    python3Packages.pip
    python3Packages.virtualenv
    scrcpy
    # seadrive-fuse-3.0.26 is marked broken in nixpkgs
    #seafile-client
    #seadrive-gui
    spotify
    sshfs
    (t3code.override {
      enableCodex = false;
      enableClaude = true;
    })
    teams-for-linux
    tuba
    usbutils
    uv
    (writeShellScriptBin "hf" ''
      exec ${lib.getExe' pkgs.uv "uvx"} --from huggingface_hub hf "$@"
    '')
    via
    vivaldi
    vlc
    vscode
    wget
    #(ytmdesktop.override {commandLineArgs = "--password-store=gnome-libsecret";})

    #fooyin
  ];

  home.sessionPath = [
    "$HOME/.local/bin"
  ];
}
