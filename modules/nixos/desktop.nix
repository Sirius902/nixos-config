{
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.my.desktop;
in {
  imports = [./mic-processing.nix];

  options.my.desktop.enable = lib.mkEnableOption "desktop environment";

  config = lib.mkIf cfg.enable {
    programs.niri = {
      enable = true;
      useNautilus = false;
    };

    xdg.portal = {
      extraPortals = [pkgs.luciole];
      config.niri."org.freedesktop.impl.portal.FileChooser" = lib.mkForce "luciole";
    };

    programs.noctalia = {
      enable = true;
      systemd.enable = true;
      recommendedServices.enable = true;
    };

    services.displayManager.noctalia-greeter = {
      enable = true;
      cursorTheme = {
        package = pkgs.pop-icon-theme;
        name = "Pop";
      };
      settings.cursor.size = 16;
    };

    services.gvfs.enable = true;
    # TODO(Sirius902) Drop once Home Manager's boot-time dconf activation stops
    # activating gvfsd without XDG_RUNTIME_DIR and stranding a dead ~/.gvfs mount.
    # https://github.com/nix-community/home-manager/issues/10203
    systemd.services =
      lib.mapAttrs' (user: _:
        lib.nameValuePair "home-manager-${utils.escapeSystemdPath user}" {
          environment.GIO_USE_VFS = "local";
        })
      config.home-manager.users;
    services.avahi.enable = lib.mkDefault true;

    i18n.inputMethod = {
      enable = true;
      type = "fcitx5";
      fcitx5 = {
        addons = [pkgs.fcitx5-mozc];
        waylandFrontend = true;
      };
    };

    qt.enable = true;

    services.printing.enable = true;

    security.rtkit.enable = true;
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
      pulse.enable = true;
    };
    my.micProcessing.enable = lib.mkDefault true;

    # NOTE(Sirius902) Force SDL applications to use PulseAudio instead of
    # native PipeWire so that Discord's PulseAudio-based stream capture can
    # see their audio.
    environment.sessionVariables = {
      SDL_AUDIODRIVER = "pulse";
      NIXOS_OZONE_WL = "1";
      # NixOS's qt.platformTheme has no xdgdesktopportal option; "gnome"
      # (qgnomeplatform-qt6) breaks Qt 6 StatusNotifier tray icons, and
      # qt.style (QT_STYLE_OVERRIDE) breaks Qt Quick Controls 2 apps.
      QT_QPA_PLATFORMTHEME = "xdgdesktopportal";
      QT_QPA_SYSTEM_ICON_THEME = "Pop";
    };

    programs.appimage = {
      enable = true;
      binfmt = true;
    };

    programs.firefox = {
      enable = true;
      policies = {
        DisableTelemetry = true;
        DisableFirefoxStudies = true;
      };
      preferences."widget.use-xdg-desktop-portal.file-picker" = 1;
    };

    fonts = {
      packages = [
        pkgs.nerd-fonts.jetbrains-mono
        pkgs.noto-fonts-cjk-sans
        pkgs.noto-fonts-cjk-serif
      ];

      fontconfig = {
        defaultFonts = {
          sansSerif = ["DejaVu Sans" "Noto Sans CJK JP"];
          serif = ["DejaVu Serif" "Noto Serif CJK JP"];
          monospace = ["DejaVu Sans Mono" "Noto Sans Mono CJK JP"];
        };

        # GTK and Qt ask for GNOME's Adwaita Sans, which isn't installed;
        # fontconfig files it under system-ui, whose list ranks Noto Sans CJK KR
        # ahead of the sans-serif defaults.
        localConf = ''
          <?xml version="1.0"?>
          <!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
          <fontconfig>
            <alias>
              <family>system-ui</family>
              <prefer><family>sans-serif</family></prefer>
            </alias>
          </fontconfig>
        '';
      };
    };

    # Currently for GParted, which relaunches itself through pkexec.
    security.polkit.enablePkexecWrapper = true;

    environment.systemPackages = [
      pkgs.chromium
      pkgs.gparted
      pkgs.hunspell
      pkgs.hunspellDicts.en_US
      pkgs.libreoffice
      pkgs.loupe
      pkgs.mission-center
      pkgs.ntfs3g
      pkgs.papers
      # TODO(Sirius902) Drop once VLC migrates from Qt 5 to Qt 6; Qt 5 predates
      # Qt::ColorScheme and ignores org.freedesktop.appearance.color-scheme.
      (pkgs.symlinkJoin {
        name = "vlc-${pkgs.vlc.version}";
        paths = [pkgs.vlc];
        nativeBuildInputs = [pkgs.makeWrapper];
        postBuild = ''
          wrapProgram $out/bin/vlc \
            --prefix QT_PLUGIN_PATH : "${pkgs.adwaita-qt}/${pkgs.qt5.qtbase.qtPluginPrefix}" \
            --set QT_STYLE_OVERRIDE adwaita-dark
          for desktop in ${pkgs.vlc}/share/applications/vlc*.desktop; do
            name=$(basename "$desktop")
            rm "$out/share/applications/$name"
            substitute "$desktop" "$out/share/applications/$name" \
              --replace-fail "${pkgs.vlc}" "$out"
          done
        '';
      })
      pkgs.wl-clipboard
      pkgs.xclip
      pkgs.xwayland-satellite
    ];
  };
}
