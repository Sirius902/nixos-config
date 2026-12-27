{
  config,
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  cfg = config.chris.games;
in {
  imports = [
    ../../modules/home/games
    ../../modules/home/savesync
    ../../modules/home/savesync/games.nix
  ];

  options.chris.games.fpsLimit = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    default = null;
    description = "MangoHud FPS cap for VRR displays.";
  };

  config = {
    my.savesync.enable = true;

    programs.mangohud = {
      enable = true;
      enableSessionWide = true;
      settings =
        {
          no_display = true;
        }
        // lib.optionalAttrs (cfg.fpsLimit != null) {
          fps_limit = cfg.fpsLimit;
          fps_limit_method = "early";
        };
    };

    xdg.configFile."gcviewer/shader.wgsl".source = ./gcviewer-shader.wgsl;

    # Proton's windows.media.speech looks for Vosk models under $XDG_CACHE_HOME/vosk.
    xdg.cacheFile."vosk/vosk-model-en-us-0.22-lgraph".source = pkgs.fetchzip {
      url = "https://alphacephei.com/vosk/models/vosk-model-en-us-0.22-lgraph.zip";
      hash = "sha256-GVheflRwix9PnQjIVFl1mkNRduaYRNvZGhTZaobTibY=";
    };

    # py-dolphin-memory-engine (used by Archipelago) scans /proc/*/comm for
    # "dolphin-emu" but the nix wrapper binary shows ".dolphin-emu-wr".
    home.sessionVariables = {
      DME_DOLPHIN_PROCESS_NAME = ".dolphin-emu-wr";
      WAYLANDDRV_FOCUS_LOSS = "0";
    };

    my.games.packages = lib.filter (lib.meta.availableOn pkgs.stdenv.hostPlatform) [
      (pkgs.bottles.override {
        removeWarningPopup = true;
      })
      pkgs.dolphin-emu
      pkgs.heroic
      pkgs.kh-melon-mix
      pkgs.kytyps5-qtlauncher_chenxiao
      pkgs.mcpelauncher-ui-qt
      pkgs.melonds
      (pkgs.withMangoHud pkgs.openmw)
      (pkgs.prismlauncher.override {
        jdks = [
          pkgs.temurin-bin-8
          (osConfig.my.jdk or pkgs.graalvmPackages.graalvm-oracle)
        ];
      })
      (pkgs.retroarch.withCores (cores: [
        cores.mupen64plus
      ]))
      pkgs.scarab
      pkgs.shadps4-qtlauncher
      (pkgs.withMangoHud pkgs.tes3mp)
      pkgs.wwrando
      pkgs.wwrando-ap
      pkgs.xenia-canary
      pkgs.xivlauncher
    ];

    home.packages = [
      pkgs.gcfeederd
      pkgs.gcviewer
      pkgs.me3
      pkgs.wineWow64Packages.unstableFull
      pkgs.winetricks
    ];
  };
}
