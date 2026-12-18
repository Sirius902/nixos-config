{
  config,
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  cfg = config.chris.desktop;
  inherit (pkgs.stdenv.hostPlatform) isLinux;
in {
  imports = [
    ./ghostty.nix
    ./mime.nix
    ./niri.nix
  ];

  options.chris.desktop = {
    enable = lib.mkEnableOption "Chris's desktop configuration";

    niriOutputs = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Host-specific output blocks included in niri/config.kdl.";
    };
  };

  config = lib.mkIf (cfg.enable && isLinux) {
    dconf.settings."org/virt-manager/virt-manager/connections" = lib.mkIf (osConfig.programs.virt-manager.enable or false) {
      autoconnect = ["qemu:///system"];
      uris = ["qemu:///system"];
    };

    gtk = {
      enable = true;
      colorScheme = "dark";
      iconTheme = {
        name = "Pop";
        package = pkgs.pop-icon-theme;
      };
      gtk2.enable = false;
    };

    programs.zsh = {
      shellAliases.open = "xdg-open 2>/dev/null";
      initContent = ''
        launch() {
          [ "$#" -gt 0 ] || return 1
          setsid --fork systemd-run --user --scope --collect --expand-environment=no -- "$@" </dev/null >/dev/null 2>&1
          exit
        }
      '';
    };

    programs.obs-studio = {
      enable = true;
      plugins = [
        pkgs.obs-studio-plugins.obs-pipewire-audio-capture
        pkgs.obs-studio-plugins.obs-vaapi
      ];
    };

    home.packages = [
      pkgs.croc
      (pkgs.discord-canary.override {withMoonlight = true;})
      pkgs.ffmpeg-full
      (pkgs.ghidra.withExtensions (exts: [
        exts.gamecube-loader
        exts.xex-loader-wv
      ]))
      pkgs.gimp
      pkgs.imagemagick
      pkgs.imhex
      pkgs.inkscape
      pkgs.intellij-idea
      pkgs.keepassxc
      pkgs.keymapp
      pkgs.krita
      pkgs.popsicle
      pkgs.qdirstat
      pkgs.spotify
      pkgs.sticky-notes
      pkgs.transmission_4-gtk
    ];
  };
}
