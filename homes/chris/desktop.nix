{
  config,
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  cfg = config.chris.desktop;
  inherit (pkgs.stdenv) hostPlatform;
  x86OnlyPackages = [
    (pkgs.discord-canary.override {withMoonlight = true;})
    pkgs.keymapp
    pkgs.spotify
  ];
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

  config = lib.mkIf (cfg.enable && hostPlatform.isLinux) {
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

    programs.mpv = {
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

    programs.obs-studio = {
      enable = true;
      plugins = [
        pkgs.obs-studio-plugins.obs-pipewire-audio-capture
      ];
    };

    home.packages =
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
        pkgs.krita
        pkgs.popsicle
        pkgs.qdirstat
        pkgs.sticky-notes
        pkgs.transmission_4-gtk
      ]
      ++ lib.optionals hostPlatform.isx86_64 x86OnlyPackages;

    assertions = lib.optionals (!hostPlatform.isx86_64) (
      map (pkg: {
        assertion = !(lib.meta.availableOn hostPlatform pkg);
        message = "${pkg.pname or pkg.name} is now available on ${hostPlatform.system}; move it out of x86OnlyPackages in homes/chris/desktop.nix.";
      })
      x86OnlyPackages
    );
  };
}
