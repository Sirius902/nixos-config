{
  lib,
  stdenv,
  rustPlatform,
  cargo,
  rustc,
  clippy,
  rustfmt,
  pkg-config,
  sqlite,
  makeWrapper,
  curl,
  jq,
  coreutils,
  savesync-server,
  glibc ? null,
  libx11 ? null,
  zenity ? null,
}: let
  inherit (stdenv.hostPlatform) isLinux;

  # Loader and GTK plugin vars Steam injects that break Nix GTK4/Zenity.
  zenityUnsetVars = [
    "LD_PRELOAD"
    "LD_AUDIT"
    "LD_LIBRARY_PATH"
    "GCONV_PATH"
    "LOCPATH"
    "LOCALE_ARCHIVE"
    "GTK_PATH"
    "GTK_IM_MODULE"
    "GTK_IM_MODULE_FILE"
    "GTK_MODULES"
    "GDK_PIXBUF_MODULE_FILE"
    "GIO_MODULE_DIR"
    "GIO_EXTRA_MODULES"
    "GSETTINGS_SCHEMA_DIR"
    "VK_ICD_FILENAMES"
    "VK_ADD_DRIVER_FILES"
    "VK_LAYER_PATH"
    "VK_ADD_LAYER_PATH"
    "LIBGL_DRIVERS_PATH"
    "__EGL_VENDOR_LIBRARY_DIRS"
  ];

  zenityGamescopeHook = ''
    if [ -n "''${DISPLAY:-}" ]; then
      _savesync_gamescope=0
      case ":''${XDG_CURRENT_DESKTOP:-}:" in
        *:gamescope:*) _savesync_gamescope=1 ;;
      esac
      if [ "''${STEAM_GAMEPADUI:-}" = 1 ] || [ "''${SteamGamepadUI:-}" = 1 ]; then
        _savesync_gamescope=1
      fi
      # SteamOS Game Mode's xdg-desktop-portal-holo hardcodes color-scheme = 0,
      # so libadwaita renders dialogs light unless overridden under Gamescope.
      if [ "$_savesync_gamescope" = 1 ]; then
        export GDK_BACKEND=x11
        export ADW_DEBUG_COLOR_SCHEME="''${ADW_DEBUG_COLOR_SCHEME:-prefer-dark}"
        "''${SAVESYNC_STAMP_BIN}" "$$" </dev/null >/dev/null 2>&1 &
      fi
      unset _savesync_gamescope
    fi
  '';
in
  rustPlatform.buildRustPackage (finalAttrs: {
    pname = "savesync";
    version = "0.1.0";

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./Cargo.toml
        ./Cargo.lock
        ./crates
      ];
    };

    cargoLock.lockFile = ./Cargo.lock;
    cargoBuildFlags = ["-p" "savesync"];
    cargoTestFlags = ["-p" "savesync" "--bin" "savesync"];

    nativeBuildInputs = lib.optionals isLinux [makeWrapper];
    buildInputs = lib.optionals isLinux [libx11];

    __structuredAttrs = true;

    # Static C entry point keeps Steam's LD_PRELOAD from breaking Nix glibc's
    # dynamic linker before savesync starts while passing the original loader
    # variables verbatim to %command%.
    postInstall = lib.optionalString isLinux ''
      mkdir -p "$out/libexec/savesync"
      mv "$out/bin/savesync" "$out/libexec/savesync/savesync-bin"
      $CC -Os -static -Wall -Wextra -Werror \
        -L${glibc.static}/lib \
        -DSAVESYNC_BIN="\"$out/libexec/savesync/savesync-bin\"" \
        -o "$out/bin/savesync" ${./shim.c}

      # Steam launch options run outside steam-launch-wrapper/reaper and
      # stripping LD_PRELOAD drops gameoverlayrenderer.so, leaving Gamescope
      # with appID == 0 unless zenity's X11 window carries STEAM_GAME.
      $CC -Os -Wall -Wextra -Werror \
        -I${libx11.dev}/include \
        -L${libx11.out}/lib -Wl,-rpath,${libx11.out}/lib \
        -o "$out/libexec/savesync/stamp-steam-game" ${./stamp-steam-game.c} -lX11

      # Force C.UTF-8 because Steam launches games with LC_ALL=C, which makes
      # GTK4 zenity's GLib option parser fail (exit 255) on UTF-8 argv strings.
      makeWrapper ${lib.escapeShellArg (lib.getExe zenity)} "$out/libexec/savesync/zenity-helper" \
        ${lib.concatMapStringsSep " " (v: "--unset ${lib.escapeShellArg v}") zenityUnsetVars} \
        --set LC_ALL C.UTF-8 \
        --set GSK_RENDERER cairo \
        --run "SAVESYNC_STAMP_BIN=\"$out/libexec/savesync/stamp-steam-game\"" \
        --run ${lib.escapeShellArg zenityGamescopeHook} \
        --unset SAVESYNC_STAMP_BIN
    '';

    passthru.tests = {
      fmt = stdenv.mkDerivation {
        name = "savesync-fmt";
        inherit (finalAttrs) src;
        nativeBuildInputs = [
          cargo
          rustfmt
        ];
        dontBuild = true;
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          cargo fmt --all -- --check
          runHook postCheck
        '';
        installPhase = ''
          touch "$out"
        '';
      };

      clippy = stdenv.mkDerivation {
        name = "savesync-clippy";
        inherit (finalAttrs) src cargoDeps;
        nativeBuildInputs = [
          rustPlatform.cargoSetupHook
          cargo
          rustc
          clippy
          pkg-config
        ];
        buildInputs = [sqlite];
        dontBuild = true;
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          cargo clippy --offline -j "$NIX_BUILD_CORES" --workspace --all-targets -- -D warnings
          runHook postCheck
        '';
        installPhase = ''
          touch "$out"
        '';
      };

      integration = stdenv.mkDerivation {
        name = "savesync-integration";
        inherit (finalAttrs) src cargoDeps;
        nativeBuildInputs = [
          rustPlatform.cargoSetupHook
          cargo
          rustc
          curl
          jq
          coreutils
        ];
        __darwinAllowLocalNetworking = true;
        dontBuild = true;
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          bash ${./test-integration.sh} \
            ${lib.escapeShellArg "${finalAttrs.finalPackage}/bin/savesync"} \
            ${lib.escapeShellArg "${savesync-server}/bin/savesync-server"} \
            ${lib.escapeShellArg (
            if isLinux
            then "linux"
            else "darwin"
          )}
          SAVESYNC_CLIENT_BIN=${lib.escapeShellArg "${finalAttrs.finalPackage}/bin/savesync"} \
          SAVESYNC_SERVER_BIN=${lib.escapeShellArg "${savesync-server}/bin/savesync-server"} \
            cargo test --offline -p savesync --test integration
          runHook postCheck
        '';
        installPhase = ''
          touch "$out"
        '';
      };
    };

    meta = {
      description = "Transactional game save synchronization client and launcher wrapper";
      license = lib.licenses.mit;
      maintainers = with lib.maintainers; [sirius902];
      platforms = lib.platforms.linux ++ lib.platforms.darwin;
      mainProgram = "savesync";
    };
  })
