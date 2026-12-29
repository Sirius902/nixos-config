{
  config,
  lib,
  osConfig ? {},
  pkgs,
  ...
}: let
  cfg = config.chris.games;
  inherit (pkgs.stdenv) hostPlatform;
  x86OnlyPackages = [
    pkgs.kytyps5-qtlauncher_chenxiao
    pkgs.shadps4-qtlauncher
    (pkgs.withMangoHud pkgs.tes3mp)
    pkgs.xenia-canary
    pkgs.xivlauncher
  ];
in {
  imports = [
    ../../modules/home/games/base.nix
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

    my.games.packages =
      [
        pkgs.dolphin-emu
        pkgs.kh-melon-mix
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
        pkgs.wwrando
        pkgs.wwrando-ap
      ]
      ++ lib.optionals hostPlatform.isx86_64 x86OnlyPackages
      # TODO(Sirius902) Re-enable on aarch64 once nixpkgs' source-built
      # dotnetCorePackages.sdk_10_0 (dotnet-stage0-vmr) builds on aarch64-linux.
      ++ lib.optionals hostPlatform.isx86_64 [pkgs.scarab]
      # Bottles, Heroic, and nixpkgs Wine expect x86 Wine/UMU runners or lack
      # ARM64 FEX PE DLLs; Aurora runs Windows titles through Steam + Aurora-Proton.
      ++ lib.optionals hostPlatform.isx86_64 [
        (pkgs.bottles.override {
          removeWarningPopup = true;
        })
        pkgs.heroic
      ];

    home.packages =
      [
        pkgs.gcfeederd
        pkgs.gcviewer
        pkgs.me3
      ]
      ++ lib.optionals hostPlatform.isx86_64 [
        pkgs.wineWow64Packages.unstableFull
        pkgs.winetricks
      ];

    assertions = lib.optionals (hostPlatform.isLinux && !hostPlatform.isx86_64) (
      map (pkg: {
        assertion = !(lib.meta.availableOn hostPlatform pkg);
        message = "${pkg.pname or pkg.name} is now available on ${hostPlatform.system}; move it out of x86OnlyPackages in homes/chris/games.nix.";
      })
      x86OnlyPackages
    );
  };
}
