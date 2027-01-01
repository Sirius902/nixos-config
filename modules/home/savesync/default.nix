{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.savesync;
  tomlFormat = pkgs.formats.toml {};
  inherit (pkgs.stdenv.hostPlatform) isLinux isDarwin;

  savesyncBin = lib.getExe cfg.package;

  # Wraps explicit executables of `pkg` with a compiled launcher (static C on
  # Linux so Steam's LD_PRELOAD cannot abort before savesync's shim runs; signed
  # Mach-O inside Contents/MacOS on Darwin so Finder/.app launches work).
  wrapBinaries = {
    gameId,
    binaries,
    pkg,
  } @ args:
    if binaries == []
    then pkg
    else
      lib.extendDerivation true (
        lib.optionalAttrs (pkg ? version) {inherit (pkg) version;}
        // lib.optionalAttrs (pkg ? pname) {inherit (pkg) pname;}
        // lib.optionalAttrs (pkg ? override && lib.isFunction pkg.override) {
          override = lib.mirrorFunctionArgs pkg.override (o: wrapBinaries (args // {pkg = pkg.override o;}));
        }
        // lib.optionalAttrs (pkg ? overrideAttrs && lib.isFunction pkg.overrideAttrs) {
          overrideAttrs = f: wrapBinaries (args // {pkg = pkg.overrideAttrs f;});
        }
      ) (
        pkgs.runCommandCC "${pkg.name}-savesync" {
          nativeBuildInputs = lib.optionals isDarwin [pkgs.darwin.signingUtils];
          dontStrip = isDarwin;
          preferLocalBuild = true;
          allowSubstitutes = false;
          passthru = (pkg.passthru or {}) // {unwrappedSavesync = pkg;};
          meta = removeAttrs (pkg.meta or {}) ["outputsToInstall"];
        } (
          if isLinux
          then ''
            shopt -s nullglob
            mkdir -p "$out"
            for entry in ${pkg}/*; do
              name=$(basename "$entry")
              if [ "$name" != "bin" ]; then
                ln -s "$entry" "$out/$name"
              fi
            done

            mkdir -p "$out/bin"
            for exe in ${pkg}/bin/*; do
              ln -s "$exe" "$out/bin/$(basename "$exe")"
            done

            wrapped=(${lib.escapeShellArgs binaries})
            for name in "''${wrapped[@]}"; do
              exe="${pkg}/bin/$name"
              if [ ! -e "$exe" ]; then
                echo "savesync: requested binary '$name' not found in ${pkg}/bin" >&2
                exit 1
              fi
              rm -f "$out/bin/$name"
              $CC -Os -static -Wall -Wextra -Werror \
                -L${pkgs.glibc.static}/lib \
                -DSAVESYNC_BIN=${lib.escapeShellArg ''"${savesyncBin}"''} \
                -DGAME_ID=${lib.escapeShellArg ''"${gameId}"''} \
                -DUNWRAPPED_BIN="\"$exe\"" \
                -o "$out/bin/$name" ${./launcher.c}
            done
          ''
          else ''
            shopt -s nullglob
            mkdir -p "$out"
            for entry in ${pkg}/*; do
              name=$(basename "$entry")
              if [ "$name" != "bin" ] && [ "$name" != "Applications" ]; then
                ln -s "$entry" "$out/$name"
              fi
            done

            mkdir -p "$out/bin"
            for exe in ${pkg}/bin/*; do
              ln -s "$exe" "$out/bin/$(basename "$exe")"
            done
            if [ -d ${pkg}/Applications ]; then
              mkdir -p "$out/Applications"
              for app in ${pkg}/Applications/*; do
                ln -s "$app" "$out/Applications/$(basename "$app")"
              done
            fi

            wrapped=(${lib.escapeShellArgs binaries})
            for name in "''${wrapped[@]}"; do
              exe="${pkg}/bin/$name"
              if [ ! -e "$exe" ]; then
                echo "savesync: requested binary '$name' not found in ${pkg}/bin" >&2
                exit 1
              fi
              rm -f "$out/bin/$name"
              real_target=$(readlink -f "$exe")
              if [[ "$real_target" == "${pkg}/Applications/"*.app/Contents/MacOS/* ]]; then
                rel="''${real_target#${pkg}/Applications/}"
                app_dir="''${rel%%/*}"
                bundle_exe=$(basename "$real_target")

                if [ -L "$out/Applications/$app_dir" ]; then
                  rm -f "$out/Applications/$app_dir"
                  mkdir -p "$out/Applications/$app_dir/Contents/MacOS"
                  for c_entry in "${pkg}/Applications/$app_dir/Contents/"*; do
                    c_name=$(basename "$c_entry")
                    if [ "$c_name" != "MacOS" ]; then
                      ln -s "$c_entry" "$out/Applications/$app_dir/Contents/$c_name"
                    fi
                  done
                  for m_entry in "${pkg}/Applications/$app_dir/Contents/MacOS/"*; do
                    ln -s "$m_entry" "$out/Applications/$app_dir/Contents/MacOS/$(basename "$m_entry")"
                  done
                fi

                rm -f "$out/Applications/$app_dir/Contents/MacOS/$bundle_exe"
                $CC -Os -Wall -Wextra -Werror \
                  -DSAVESYNC_BIN=${lib.escapeShellArg ''"${savesyncBin}"''} \
                  -DGAME_ID=${lib.escapeShellArg ''"${gameId}"''} \
                  -DUNWRAPPED_BIN="\"$real_target\"" \
                  -o "$out/Applications/$app_dir/Contents/MacOS/$bundle_exe" ${./launcher.c}
                sign "$out/Applications/$app_dir/Contents/MacOS/$bundle_exe"
                ln -s "$out/Applications/$app_dir/Contents/MacOS/$bundle_exe" "$out/bin/$name"
              else
                $CC -Os -Wall -Wextra -Werror \
                  -DSAVESYNC_BIN=${lib.escapeShellArg ''"${savesyncBin}"''} \
                  -DGAME_ID=${lib.escapeShellArg ''"${gameId}"''} \
                  -DUNWRAPPED_BIN="\"$exe\"" \
                  -o "$out/bin/$name" ${./launcher.c}
                sign "$out/bin/$name"
              fi
            done
          ''
        )
      );

  renderRoot = root:
    lib.optionalAttrs (root.path != null) {inherit (root) path;}
    // lib.optionalAttrs (root.steamAppId != null) {steam_app_id = root.steamAppId;}
    // lib.optionalAttrs (root.subpath != null) {inherit (root) subpath;}
    // {
      inherit (root) include exclude;
    };

  clientConfigToml = tomlFormat.generate "savesync-config.toml" (
    {
      server_host = cfg.serverHost;
      server_port = cfg.serverPort;
      tailscale_fqdn = cfg.tailscaleFqdn;
      allow_insecure_http = cfg.allowInsecureHttp;
      inherit (cfg) ui;
      max_backups = cfg.maxBackups;
      games =
        lib.mapAttrs (_: game: {
          rules_version = game.rulesVersion;
          roots = lib.mapAttrs (_: renderRoot) game.roots;
        })
        cfg.games;
    }
    // lib.optionalAttrs (cfg.serverUrl != null) {server_url = cfg.serverUrl;}
    // lib.optionalAttrs (cfg.tailscaleSocket != null) {tailscale_socket = cfg.tailscaleSocket;}
    // lib.optionalAttrs (cfg.proxy != null) {inherit (cfg) proxy;}
    // lib.optionalAttrs (cfg.tokenFile != null) {token_file = cfg.tokenFile;}
  );

  rootSubmodule = lib.types.submodule {
    options = {
      path = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Base directory path (supports ~, \${HOME}, \${XDG_DATA_HOME}, \${XDG_CONFIG_HOME}).";
      };
      steamAppId = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Steam AppID resolved automatically via libraryfolders.vdf.";
      };
      subpath = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional relative subpath appended to path or Steam compatdata/<appid>.";
      };
      include = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = ["**/*"];
      };
      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
      };
    };
  };

  gameSubmodule = lib.types.submodule ({name, ...}: {
    options = {
      wrap = {
        enable = lib.mkEnableOption "auto-wrapping matching packages in my.games.packages";
        pname = lib.mkOption {
          type = lib.types.nonEmptyStr;
          default = name;
          defaultText = lib.literalMD "the game attr name";
          description = "Package `pname` in `my.games.packages` to wrap.";
        };
        binaries = lib.mkOption {
          type = lib.types.nullOr (lib.types.nonEmptyListOf lib.types.nonEmptyStr);
          default = null;
          defaultText = lib.literalMD "`[(pkg.meta.mainProgram or pkg.pname)]`";
          description = "Executables in `bin/` to wrap; defaults to `meta.mainProgram` (or `pname`).";
        };
      };
      rulesVersion = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1;
        description = "Monotonic version bumped whenever include/exclude globs or roots change.";
      };
      roots = lib.mkOption {
        type = lib.types.attrsOf rootSubmodule;
        default = {};
      };
    };
  });

  wrappedGames = lib.filterAttrs (_: game: game.wrap.enable) cfg.games;
  wrappedPnames = lib.mapAttrsToList (_: game: game.wrap.pname) wrappedGames;
  duplicatePnames = lib.unique (
    lib.filter (p: lib.count (x: x == p) wrappedPnames > 1) wrappedPnames
  );
  wrappedByPname =
    lib.mapAttrs' (gameId: game:
      lib.nameValuePair game.wrap.pname {
        inherit gameId;
        inherit (game.wrap) binaries;
      })
    wrappedGames;
  emptyRootGames = lib.attrNames (lib.filterAttrs (_: game: game.roots == {}) cfg.games);

  wrapIfTracked = pkg: let
    pname = pkg.pname or null;
    match =
      if builtins.isString pname && wrappedByPname ? ${pname}
      then wrappedByPname.${pname}
      else null;
    mainProgram = pkg.meta.mainProgram or null;
    defaultBin =
      if builtins.isString mainProgram && mainProgram != ""
      then mainProgram
      else pname;
  in
    if match != null
    then
      wrapBinaries {
        inherit (match) gameId;
        binaries =
          if match.binaries != null
          then match.binaries
          else [defaultBin];
        inherit pkg;
      }
    else pkg;
in {
  imports = [../games/options.nix];

  options.my.savesync = {
    enable = lib.mkEnableOption "savesync transactional game save synchronization client";

    package = lib.mkPackageOption pkgs "savesync" {};

    serverHost = lib.mkOption {
      type = lib.types.str;
      default = "hee-ho";
      description = "Short Tailscale hostname of the primary savesync server (single place to change on migration).";
    };

    serverPort = lib.mkOption {
      type = lib.types.port;
      default = 8420;
    };

    tailscaleFqdn = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Resolve local tailscaled's MagicDNSSuffix at runtime to form <serverHost>.<suffix>.";
    };

    tailscaleSocket = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };

    serverUrl = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional explicit server URL overriding serverHost/serverPort.";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional proxy URL (e.g. socks5h://127.0.0.1:1055 for rootless user-mode Tailscale).";
    };

    tokenFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
    };

    allowInsecureHttp = lib.mkOption {
      type = lib.types.bool;
      default = false;
    };

    ui = lib.mkOption {
      type = lib.types.enum ["auto" "zenity" "osascript" "tty" "none"];
      default = "auto";
    };

    maxBackups = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
    };

    games = lib.mkOption {
      type = lib.types.attrsOf gameSubmodule;
      default = {};
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = duplicatePnames == [];
        message = "my.savesync.games entries with wrap.enable must have unique wrap.pname values (duplicates: ${lib.concatStringsSep ", " duplicatePnames}).";
      }
      {
        assertion = emptyRootGames == [];
        message = "my.savesync.games entries must declare at least one root (empty: ${lib.concatStringsSep ", " emptyRootGames}).";
      }
    ];

    home.packages = [cfg.package];

    # Explicit ~/.config/savesync/config.toml on both Linux and Darwin (matches
    # savesync's XDG lookup so macOS Finder/Spotlight .app launches find it).
    xdg.configFile."savesync/config.toml".source = clientConfigToml;

    # Run outside runtime wrappers like wrapForSteam so savesync executes before game driver overrides.
    my.games.wrappers = lib.mkAfter [wrapIfTracked];
  };
}
