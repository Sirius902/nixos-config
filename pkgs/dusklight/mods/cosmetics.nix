{
  stdenv,
  lib,
  cmake,
  ninja,
  pkg-config,
  fetchFromGitHub,
  apple-sdk_15,
  darwinMinVersionHook,
  dusklight,
  fmt,
  unzip,
  nix-update-script,
}: let
  xxhashVersion = "0.8.3";

  xxhash-src = fetchFromGitHub {
    owner = "Cyan4973";
    repo = "xxHash";
    tag = "v${xxhashVersion}";
    hash = "sha256-h6kohM+NxvQ89R9NEXZcYBG2wPOuB4mcyPfofKrx9wQ=";
  };
in
  stdenv.mkDerivation (finalAttrs: {
    pname = "dusklight-cosmetics";
    version = "0-unstable-2026-09-18";

    src = fetchFromGitHub {
      owner = "TwilitRealm";
      repo = "dusklight-cosmetics";
      rev = "fd93491089fa95441789244f2b2fd22a451ecbcc";
      hash = "sha256-NjXEGO7mwK67/uKbP/4KPdA402lAbxvKHiuE2Ex+K6Y=";
    };

    postPatch = ''
      actual=$(sed -n '/^ *xxhash$/,/^ *)/s/^ *GIT_TAG *\([^ ]*\).*/\1/p' CMakeLists.txt)
      if [[ "$actual" != "v${xxhashVersion}" ]]; then
        echo "error: xxhash version mismatch: expected 'v${xxhashVersion}', got '$actual'"
        echo "update xxhashVersion in cosmetics.nix"
        exit 1
      fi
    '';

    nativeBuildInputs =
      [
        cmake
        ninja
        pkg-config
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        (darwinMinVersionHook "15.0")
      ];

    buildInputs =
      [
        fmt
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        apple-sdk_15
      ];

    ninjaFlags = ["cosmetics_package"];

    cmakeFlags =
      [
        (lib.cmakeBool "CMAKE_FIND_PACKAGE_TARGETS_GLOBAL" true)
        (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_XXHASH" "${xxhash-src}")
        (lib.cmakeFeature "DUSKLIGHT_DIR" "${dusklight.src}")
        (lib.cmakeBool "BUILD_SHARED_LIBS" false)
        # TODO(Sirius902) Drop once the mod SDK requests C++23; the game headers
        # it exposes use C++23 but mods are only built as C++20.
        (lib.cmakeFeature "CMAKE_CXX_STANDARD" "23")
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        # A game-feature mod links against the game binary with -bundle_loader;
        # without this the SDK downloads a link stub over the network.
        (lib.cmakeFeature "DUSK_GAME_EXE" "${dusklight}/Applications/Dusklight.app/Contents/MacOS/Dusklight")
      ];

    # mod.so lives inside a compressed .dusk archive where Nix cannot scan or
    # track runtime references; it only needs standard C/C++ libraries already
    # loaded by the host dusklight process.
    env = lib.optionalAttrs stdenv.hostPlatform.isLinux {
      NIX_DONT_SET_RPATH = "1";
      NIX_NO_SELF_RPATH = "1";
    };

    installPhase = ''
      runHook preInstall

      install -Dm444 -t $out/lib/${finalAttrs.pname} mods/cosmetics.dusk

      runHook postInstall
    '';

    doInstallCheck = stdenv.hostPlatform.isLinux;
    nativeInstallCheckInputs = lib.optionals stdenv.hostPlatform.isLinux [unzip];
    installCheckPhase = ''
      runHook preInstallCheck

      unzip -p $out/lib/${finalAttrs.pname}/cosmetics.dusk lib/linux-x86_64/mod.so > "$TMPDIR/mod.so"
      if readelf -d "$TMPDIR/mod.so" | grep -F /nix/store; then
        echo "error: mod.so contains untracked /nix/store references" >&2
        exit 1
      fi

      runHook postInstallCheck
    '';

    strictDeps = true;
    __structuredAttrs = true;

    passthru.updateScript = nix-update-script {
      extraArgs = [
        "--version=branch"
        "--version-regex=(0-unstable-.*)"
      ];
    };

    meta = {
      homepage = "https://github.com/TwilitRealm/dusklight-cosmetics";
      description = "Cosmetic customization mod for Dusklight";
      maintainers = with lib.maintainers; [sirius902];
      platforms = ["x86_64-linux" "aarch64-darwin"];
      license = lib.licenses.unfree;
    };
  })
