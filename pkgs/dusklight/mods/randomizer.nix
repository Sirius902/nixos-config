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
  base64pp-src = fetchFromGitHub {
    owner = "matheusgomes28";
    repo = "base64pp";
    tag = "v0.2.0-rc0";
    hash = "sha256-DYdnjbdZmQFOizg2SwAu35kWA0F72tE6ywe00azlqxk=";
  };

  battery-embed-src = fetchFromGitHub {
    owner = "batterycenter";
    repo = "embed";
    rev = "fdbae3fa33e96824726b68d9a8f64ba6be3833c6";
    hash = "sha256-yCLADGd8VITzIWr3aEt+jrzUDAKTk3YljNOuToK1zio=";
  };

  yaml-cpp-src = fetchFromGitHub {
    owner = "jbeder";
    repo = "yaml-cpp";
    tag = "yaml-cpp-0.9.0";
    hash = "sha256-+FOsPQY44h1g9tEw3O281LkiYKXdW2jnFKw+oTRkhGw=";
  };
in
  stdenv.mkDerivation (finalAttrs: {
    pname = "dusklight-randomizer";
    version = "0-unstable-2026-10-28";

    src = fetchFromGitHub {
      owner = "TwilitRealm";
      repo = "dusklight-randomizer";
      rev = "8d8684c3648e63484685b9edfc8e5c2249921b79";
      hash = "sha256-hWRB8wMt+N7IZgUvaqm45A2l1QUMP1znnturL6eGqIk=";
    };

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

    # base64pp's CMakeLists generates its export header into its own source tree.
    preConfigure = ''
      cp -r --no-preserve=mode ${base64pp-src} base64pp-src
      cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_BASE64PP=$PWD/base64pp-src")
    '';

    # randomizer_generator_tests computes RANDO_LOGIC_TESTS_PATH from
    # CMAKE_SOURCE_DIR, which out of tree is the mod directory rather than the
    # game root.
    ninjaFlags = ["randomizer_package"];

    cmakeFlags =
      [
        (lib.cmakeBool "CMAKE_FIND_PACKAGE_TARGETS_GLOBAL" true)
        (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_BATTERY-EMBED" "${battery-embed-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_YAML-CPP" "${yaml-cpp-src}")
        (lib.cmakeFeature "DUSKLIGHT_DIR" "${dusklight.src}")
        (lib.cmakeBool "BUILD_SHARED_LIBS" false)
      ]
      ++ lib.optionals stdenv.cc.isClang [
        # Nothing here imports a C++20 module, and the scan CMP0155 forces on
        # anyway runs clang-scan-deps outside the cc wrapper that puts libc++
        # on the include path.
        (lib.cmakeBool "CMAKE_CXX_SCAN_FOR_MODULES" false)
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

      install -Dm444 -t $out/lib/${finalAttrs.pname} mods/randomizer.dusk

      runHook postInstall
    '';

    doInstallCheck = stdenv.hostPlatform.isLinux;
    nativeInstallCheckInputs = lib.optionals stdenv.hostPlatform.isLinux [unzip];
    installCheckPhase = ''
      runHook preInstallCheck

      unzip -p $out/lib/${finalAttrs.pname}/randomizer.dusk lib/linux-x86_64/mod.so > "$TMPDIR/mod.so"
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
      homepage = "https://github.com/TwilitRealm/dusklight-randomizer";
      description = "Randomizer mod for Dusklight";
      maintainers = with lib.maintainers; [sirius902];
      platforms = ["x86_64-linux" "aarch64-darwin"];
      license = lib.licenses.unfree;
    };
  })
