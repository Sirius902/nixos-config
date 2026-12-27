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

  options.my.desktop = {
    enable = lib.mkEnableOption "desktop environment";
    minimal = lib.mkEnableOption "minimal desktop without heavy apps and optional subsystems";
  };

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
      settings = {
        appearance = {
          scheme = "Kanagawa";
          theme_mode = "dark";
        };
        cursor.size = 16;
      };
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
    services.avahi = {
      enable = lib.mkDefault true;
      nssmdns4 = lib.mkIf config.services.avahi.enable (lib.mkDefault true);
    };

    i18n.inputMethod = {
      enable = true;
      type = "fcitx5";
      fcitx5 = {
        addons = [pkgs.fcitx5-mozc];
        waylandFrontend = true;
        settings = {
          globalOptions."Hotkey/TriggerKeys"."0" = "Super+space";
          inputMethod = {
            GroupOrder."0" = "Default";
            "Groups/0" = {
              Name = "Default";
              "Default Layout" = "us";
              DefaultIM = "mozc";
            };
            "Groups/0/Items/0".Name = "keyboard-us";
            "Groups/0/Items/1".Name = "mozc";
          };
        };
      };
    };

    qt.enable = true;

    services.printing.enable = lib.mkIf (!cfg.minimal) true;

    security.rtkit.enable = true;
    services.pipewire = {
      enable = true;
      alsa.enable = true;
      alsa.support32Bit = lib.mkDefault pkgs.stdenv.hostPlatform.isx86_64;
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

    programs.appimage = lib.mkIf (!cfg.minimal) {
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
    security.polkit.enablePkexecWrapper = lib.mkIf (!cfg.minimal) true;

    environment.systemPackages =
      [
        pkgs.loupe
        pkgs.mission-center
        pkgs.wl-clipboard
        pkgs.xclip
        pkgs.xwayland-satellite
      ]
      ++ lib.optionals (!cfg.minimal) [
        pkgs.chromium
        pkgs.gparted
        pkgs.hunspell
        pkgs.hunspellDicts.en_US
        pkgs.libreoffice
        pkgs.papers
      ];
  };
}
