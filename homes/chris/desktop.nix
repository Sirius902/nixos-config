{
  config,
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  cfg = config.chris.desktop;
  inherit (pkgs.stdenv.hostPlatform) isLinux isx86_64;
in {
  imports = [
    ./ghostty.nix
    ./mime.nix
    ./niri.nix
  ];

  options.chris.desktop = {
    enable = lib.mkEnableOption "Chris's desktop configuration";

    minimal = lib.mkOption {
      type = lib.types.bool;
      default = osConfig.my.desktop.minimal or false;
      description = "Omit heavy desktop applications.";
    };

    niriOutputs = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Host-specific output blocks included in niri/config.kdl.";
    };
  };

  config = lib.mkIf (cfg.enable && isLinux) {
    xdg = {
      userDirs = {
        enable = true;
        createDirectories = true;
        projects = "${config.home.homeDirectory}/Dev";
      };
      configFile."user-dirs.dirs".force = true;
    };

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

    programs.mpv = lib.mkIf (!cfg.minimal) {
      enable = true;
      scripts = [pkgs.mpvScripts.mpris];
      defaultProfiles = ["high-quality"];
      config = {
        hwdec = "auto-safe";
        keep-open = true;
        screenshot-dir = "~/Pictures/Screenshots";
        sub-auto = "fuzzy";
        video-sync = "display-resample";
      };
      scriptOpts.osc = {
        audioonlyscreen = true;
        timetotal = true;
      };
    };

    programs.obs-studio = lib.mkIf (!cfg.minimal) {
      enable = true;
      plugins = [
        pkgs.obs-studio-plugins.obs-pipewire-audio-capture
      ];
    };

    home.packages = lib.optionals (!cfg.minimal) (
      [
        pkgs.ffmpeg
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
        pkgs.krita
        pkgs.popsicle
        pkgs.qdirstat
        pkgs.sticky-notes
        pkgs.transmission_4-gtk
      ]
      ++ lib.optionals isx86_64 [
        (pkgs.discord-canary.override {withMoonlight = true;})
        pkgs.keymapp
        pkgs.spotify
      ]
    );
  };
}
