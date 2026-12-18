{
  stdenv,
  lib,
  cmake,
  pkg-config,
  fetchFromGitHub,
  fetchurl,
  fetchzip,
  runCommand,
  apple-sdk_15,
  darwinMinVersionHook,
  darwin,
  # Linux
  wayland,
  wayland-scanner,
  libx11,
  libxcursor,
  libxi,
  libxcb,
  libxrandr,
  libxscrnsaver,
  libxtst,
  libjpeg,
  libxkbcommon,
  libglvnd,
  vulkan-loader,
  # Common
  cxxopts,
  abseil-cpp,
  sdl3,
  fmt,
  freetype,
  zstd,
  nlohmann_json,
  nodtool,
  buildPackages,
  nix-update-script,
  # Options
  dawnVersion ? "v20260807.225922",
  dawnHashes ? {
    darwin = "sha256-pM15OoUdHZ84Y9iORsvgahE6FzvQFOtjry0nNWvIqHo=";
    linux = "sha256-deRtiZ221q6PO9zejJBwa56fCM63KEh6y2p7nM+MOYU=";
  },
  nodVersion ? "v2.0.0-alpha.12",
  nodHashes ? {
    darwin = "sha256-drh+u90TCMNzHbFOzjFW44+uPH5WRE+flvW0nW5rdwM=";
    linux = "sha256-UepkfyagQmv2DGt4BOkl8g4xX+TxGNd0IXV93Xbmca4=";
  },
  # nixpkgs' nodtool only builds on Linux.
  nodFromSource ? stdenv.hostPlatform.isLinux,
  nodSrcHash ? "sha256-15gAlOCYgT7sNKG0FQHh/YnFLi/7YA5wtXGagh/5i/Y=",
  nodCargoHash ? "sha256-AxjCefkC+EQf0WM7bKF7Hn7ToCBTROsowoffxIzLREE=",
  symgenVersion ? "1.3.6",
  symgenHashes ? {
    darwin = "sha256-a4NvT9flf8GYymv7PgFhUEyY8r4mIoGYSb/D8mXt9K8=";
    linux = "sha256-I2vFzUvaA6jdU6RTHv/x/sO80ZsJiQiTubb49a538EE=";
  },
  symgenFromSource ? stdenv.hostPlatform.isLinux,
  symgenSrcHash ? "sha256-QSUGZsqnR9I50crc/XC5TAKqoGiNswd+mXl702RJLsM=",
  symgenCargoHash ? "sha256-LH6AC5vCpLHhjTP6GMhxczB+sQT0Y7z6D1VJRPdswDI=",
  funchookVersion ? "v1.1.3",
  funchookHash ? "sha256-u/RXMNyKL6L7p5gEFnAQTErPXXGKXv74jbYlBbG0Wy4=",
  capstoneVersion ? "4.0.2",
  capstoneHash ? "sha256-XMwQ7UaPC8YYu4yxsE4bbR3leYPfBHu5iixSLz05r3g=",
  rmluiUrl ? "https://github.com/encounter/RmlUi/archive/f00a0fee38391b2f927114e11bea18dc0a7dba1e.tar.gz",
  rmluiHash ? "sha256-pyTD/WXdmJmcCgqMjn11bYFHrEshZ4/SiJVOVGSs9M0=",
  tracyUrl ? "https://github.com/wolfpld/tracy/archive/refs/tags/v0.14.1.zip",
  tracyHash ? "sha256-vcLI9jb7eYcR162LgBQ2P4A0oiZuYRfYRQiDhlAk5TI=",
  # Revisions that predate the mods framework set this false.
  hasInTreeMods ? true,
  # Revisions that predate the borealis submodule set this false.
  hasBorealis ? true,
}: let
  dawn-src = fetchzip {
    url = let
      platform =
        if stdenv.hostPlatform.isDarwin
        then "darwin-arm64"
        else "linux-x86_64";
    in "https://github.com/encounter/dawn/releases/download/${dawnVersion}/dawn-${platform}.tar.gz";
    hash =
      if stdenv.hostPlatform.isDarwin
      then dawnHashes.darwin
      else dawnHashes.linux;
    stripRoot = false;
  };

  nod-src = fetchzip {
    url = let
      platform =
        if stdenv.hostPlatform.isDarwin
        then "macos-arm64"
        else "linux-x86_64";
    in "https://github.com/encounter/nod/releases/download/${nodVersion}/libnod-${platform}.tar.gz";
    hash =
      if stdenv.hostPlatform.isDarwin
      then nodHashes.darwin
      else nodHashes.linux;
    stripRoot = false;
  };

  nod = nodtool.overrideAttrs (_: prevAttrs: {
    version = lib.removePrefix "v" nodVersion;
    src = prevAttrs.src.override {
      tag = nodVersion;
      rev = null;
      hash = nodSrcHash;
    };
    cargoHash = nodCargoHash;
  });

  imguiRev = "v1.91.9b-docking";
  imguiUrl = "https://github.com/ocornut/imgui/archive/refs/tags/${imguiRev}.tar.gz";

  imgui-src = fetchFromGitHub {
    owner = "ocornut";
    repo = "imgui";
    tag = imguiRev;
    hash = "sha256-mQOJ6jCN+7VopgZ61yzaCnt4R1QLrW7+47xxMhFRHLQ=";
  };

  minizUrl = "https://github.com/richgel999/miniz/releases/download/3.0.2/miniz-3.0.2.zip";

  miniz-src = fetchzip {
    url = minizUrl;
    hash = "sha256-DXysXkQEmoDAMMg1F8KexkwpXNyiHNzLJqXR9SMEkxk=";
    stripRoot = false;
  };

  picosha2Url = "https://github.com/okdshin/PicoSHA2/archive/refs/tags/v1.0.1.tar.gz";

  picosha2-src = fetchzip {
    url = picosha2Url;
    hash = "sha256-3psCzbrwR+vO9TyTKOx+gEaWuHDx6pSgLOQ3DqrJsnI=";
  };

  xxhashUrl = "https://github.com/Cyan4973/xxHash/archive/refs/tags/v0.8.3.tar.gz";

  xxhash-src = fetchzip {
    url = xxhashUrl;
    hash = "sha256-h6kohM+NxvQ89R9NEXZcYBG2wPOuB4mcyPfofKrx9wQ=";
  };

  sqliteUrl = "https://sqlite.org/2026/sqlite-amalgamation-3510300.zip";

  sqlite-src = fetchzip {
    url = sqliteUrl;
    hash = "sha256-pNMR8zxaaqfAzQ0AQBOXMct4usdjey1Q0Gnitg06UhM=";
  };

  rmlui-src = fetchzip {
    url = rmluiUrl;
    hash = rmluiHash;
  };

  tracy-src = fetchzip {
    url = tracyUrl;
    hash = tracyHash;
  };

  funchook-src =
    if funchookVersion == null
    then null
    else
      fetchFromGitHub {
        owner = "kubo";
        repo = "funchook";
        tag = funchookVersion;
        hash = funchookHash;
        fetchSubmodules = true;
      };

  capstone-src = fetchFromGitHub {
    owner = "capstone-engine";
    repo = "capstone";
    tag = capstoneVersion;
    hash = capstoneHash;
  };

  # `executable = true` changes a flat fetch hash to recursive mode.
  symgen-bin =
    if symgenVersion == null
    then null
    else
      fetchurl {
        url = let
          platform =
            if stdenv.buildPlatform.isDarwin
            then "macos-arm64"
            else "linux-x86_64";
        in "https://github.com/encounter/symgen/releases/download/v${symgenVersion}/symgen-${platform}";
        hash =
          if stdenv.buildPlatform.isDarwin
          then symgenHashes.darwin
          else symgenHashes.linux;
      };

  symgen =
    if symgenVersion == null
    then null
    else if symgenFromSource
    then
      buildPackages.rustPlatform.buildRustPackage (finalAttrs: {
        pname = "symgen";
        version = symgenVersion;
        src = fetchFromGitHub {
          owner = "encounter";
          repo = "symgen";
          tag = "v${finalAttrs.version}";
          hash = symgenSrcHash;
        };
        cargoHash = symgenCargoHash;
        __structuredAttrs = true;
        # build.rs shells out to `git rev-parse HEAD` to populate GIT_COMMIT_SHA.
        postPatch = "rm build.rs";
        env.GIT_COMMIT_SHA = "";
        nativeBuildInputs = [buildPackages.pkg-config];
        buildInputs = [buildPackages.zstd];
        meta.mainProgram = "symgen";
      })
    else
      # SYMGEN_PATH does not make the downloaded release executable itself.
      runCommand "symgen-${symgenVersion}" {} ''
        install -Dm755 ${symgen-bin} $out/bin/symgen
      '';
in
  stdenv.mkDerivation (finalAttrs: {
    pname = "dusklight";
    version = "2.0.4-unstable-2026-12-13";

    src = fetchFromGitHub {
      owner = "TwilitRealm";
      repo = "dusklight";
      rev = "cc279a3f3098c91caedced0031e3462bdfa2373b";
      hash = "sha256-D/R2IrjNq+ZSKDJGym/61b0O5jH6A9Cko9r7xyh/g1s=";
      fetchSubmodules = true;
    };

    postPatch = ''
      sed -i '/add_subdirectory(tests)/d' extern/aurora/CMakeLists.txt

      ${lib.optionalString hasInTreeMods ''
        # Each mod under mods/ is its own derivation (pkgs/dusklight/mods). CMake
        # configures every add_subdirectory regardless of what gets built, so leaving
        # them in drags the randomizer's FetchContent dependencies into the game build.
        substituteInPlace CMakeLists.txt \
          --replace-fail "if (DUSK_ENABLE_CODE_MODS AND CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)" \
            "if (FALSE)"
      ''}

      check_version() {
        local name="$1" expected="$2" var="$3"
        local file=extern/aurora/cmake/AuroraDependencyVersions.cmake
        [[ -f "$file" ]] || file=extern/aurora/CMakeLists.txt
        actual=$(sed -n "s/.*_aurora_dependency_version($var \"\([^\"]*\)\".*/\1/p" "$file")
        if [[ "$actual" != "$expected" ]]; then
          echo "error: $name version mismatch: expected '$expected', got '$actual'"
          echo "update $name in package.nix"
          exit 1
        fi
      }
      check_version "dawn" "${dawnVersion}" AURORA_DAWN_VERSION
      check_version "nod" "${nodVersion}" AURORA_NOD_VERSION

      check_url() {
        local name="$1" expected="$2" file="$3" prefix="$4"
        local actual
        # A revision predating the dependency declares nothing to check, and
        # stdenv's `set -e -o pipefail` would abort on that grep's empty match
        # before the emptiness test could pass it.
        actual=$(grep -oE "$prefix[^\"[:space:]]*" "$file" | head -1 || true)
        [[ -n "$actual" ]] || return 0
        if [[ "$actual" != "$expected" ]]; then
          echo "error: $name source mismatch: expected '$expected', got '$actual'"
          echo "update $name in package.nix"
          exit 1
        fi
      }
      check_url rmlui "${rmluiUrl}" extern/aurora/extern/CMakeLists.txt \
        "https://github.com/[^/]+/RmlUi/archive/"
      check_url imgui "${imguiUrl}" extern/aurora/extern/CMakeLists.txt \
        "https://github.com/ocornut/imgui/archive/"
      check_url sqlite3 "${sqliteUrl}" extern/aurora/extern/CMakeLists.txt \
        "https://sqlite.org/"
      check_url miniz "${minizUrl}" CMakeLists.txt \
        "https://github.com/richgel999/miniz/"
      check_url picosha2 "${picosha2Url}" CMakeLists.txt \
        "https://github.com/okdshin/PicoSHA2/"
      check_url tracy "${tracyUrl}" extern/aurora/extern/CMakeLists.txt \
        "https://github.com/wolfpld/tracy/archive/"
      check_url xxhash "${xxhashUrl}" extern/aurora/extern/CMakeLists.txt \
        "https://github.com/Cyan4973/xxHash/archive/"

      check_pin() {
        local name="$1" expected="$2" actual="$3"
        if [[ "$actual" != "$expected" ]]; then
          echo "error: $name version mismatch: expected '$expected', got '$actual'"
          echo "update ''${name}Version in package.nix"
          exit 1
        fi
      }
      ${lib.optionalString (symgenVersion != null) ''
        check_pin symgen "${symgenVersion}" \
          "$(sed -n 's/^set(_SYMGEN_VERSION "\([^"]*\)").*/\1/p' cmake/SymbolManifest.cmake 2>/dev/null)"
      ''}

      ${lib.optionalString (funchookVersion != null) ''
        check_pin funchook "${funchookVersion}" \
          "$(sed -n '/FetchContent_Declare(funchook/,/^ *)/s/^ *GIT_TAG *\([^ ]*\).*/\1/p' CMakeLists.txt)"

        cp -r ${funchook-src} funchook-src
        cp -r ${capstone-src} capstone-src
        chmod -R +w funchook-src capstone-src
        cmake -DSOURCE_DIR="$PWD/funchook-src" -P cmake/PatchFunchook.cmake
        # funchook's add_subdirectory and the patch step dusklight injects both
        # hardcode capstone at funchook's own binary dir, so the vendored copy
        # has to be staged into that path instead of replacing SOURCE_DIR.
        substituteInPlace funchook-src/cmake/capstone.cmake.in \
          --replace-fail "GIT_REPOSITORY    https://github.com/aquynh/capstone.git" \
            "DOWNLOAD_COMMAND  \"\''${CMAKE_COMMAND}\" -E copy_directory \"$PWD/capstone-src\" <SOURCE_DIR>" \
          --replace-fail "GIT_TAG           ${capstoneVersion}" ""
      ''}

      # aurora's internal.hpp uses std::memcpy without including <cstring>.
      substituteInPlace extern/aurora/lib/internal.hpp \
        --replace-fail "#include <cstdint>" "#include <cstdint>''\n#include <cstring>"
    '';

    preConfigure = lib.optionalString (funchookVersion != null) ''
      cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_FUNCHOOK=$PWD/funchook-src")
    '';

    nativeBuildInputs =
      [
        cmake
        pkg-config
      ]
      ++ lib.optionals stdenv.hostPlatform.isLinux [
        wayland-scanner
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        darwin.autoSignDarwinBinariesHook
        (darwinMinVersionHook "15.0")
      ];

    buildInputs =
      [
        cxxopts
        abseil-cpp
        sdl3
        fmt
        nlohmann_json
        freetype
        libjpeg
        zstd
      ]
      ++ lib.optionals stdenv.hostPlatform.isDarwin [
        apple-sdk_15
      ]
      ++ lib.optionals stdenv.hostPlatform.isLinux [
        wayland
        libx11
        libxcursor
        libxi
        libxcb
        libxrandr
        libxscrnsaver
        libxtst
        libxkbcommon
        libglvnd
        vulkan-loader
      ]
      ++ lib.optionals nodFromSource [
        nod
      ];

    cmakeFlags =
      [
        (lib.cmakeFeature "BOREALIS_APP_VERSION_OVERRIDE" "nix-${builtins.substring 0 7 finalAttrs.src.rev}")
        (lib.cmakeFeature "DUSK_VERSION_OVERRIDE" "nix-${builtins.substring 0 7 finalAttrs.src.rev}")
        (lib.cmakeBool "CMAKE_FIND_PACKAGE_TARGETS_GLOBAL" true)
        # aurora prefers a system Tracy and only falls back to FetchContent, so
        # the lookup has to stay disabled for the source dir below to be reached
        # at all.
        (lib.cmakeBool "CMAKE_DISABLE_FIND_PACKAGE_Tracy" true)
        (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_CXXOPTS" "${cxxopts.src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_JSON" "${nlohmann_json.src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_MINIZ" "${miniz-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_PICOSHA2" "${picosha2-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_DAWN_PREBUILT" "${dawn-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_XXHASH" "${xxhash-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_FMT" "${fmt.src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_TRACY" "${tracy-src}")
      ]
      ++ lib.optionals (!nodFromSource) [
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_NOD_PREBUILT" "${nod-src}")
      ]
      ++ [
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_FREETYPE" "${freetype.src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_ZSTD" "${zstd.src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_SQLITE3" "${sqlite-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_IMGUI" "${imgui-src}")
        (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_RMLUI" "${rmlui-src}")
        (lib.cmakeFeature "AURORA_SDL3_PROVIDER" "system")
        (lib.cmakeFeature "AURORA_NOD_PROVIDER" (
          if nodFromSource
          then "system"
          else "package"
        ))
        (lib.cmakeBool "BUILD_SHARED_LIBS" false)
        (lib.cmakeBool "CMAKE_CROSSCOMPILING" true)
        (lib.cmakeBool "CMAKE_BUILD_WITH_INSTALL_RPATH" true)
      ]
      ++ lib.optionals nodFromSource [
        (lib.cmakeFeature "AURORA_NOD_LINKAGE" "static")
      ]
      ++ lib.optionals (symgenVersion != null) [
        (lib.cmakeFeature "SYMGEN_PATH" (lib.getExe' symgen "symgen"))
      ];

    # cxxopts' CXXOPTS_USE_UNICODE mode injects std::begin/end overloads for
    # icu::UnicodeString whose implicit char16_t constructor makes bool look
    # iterable to nlohmann::json's traits, breaking to_json resolution.
    env.NIX_CFLAGS_COMPILE = "-DUNISTR_FROM_CHAR_EXPLICIT=explicit";

    # Dawn dlopens the Vulkan and EGL loaders by soname, which the RPATH shrink
    # would drop as unneeded. The path is set at link time because growing the
    # RUNPATH afterwards adds a program header, which lands on the symbol
    # manifest symgen packs right behind the header table.
    env.NIX_LDFLAGS = lib.optionalString stdenv.hostPlatform.isLinux "-rpath ${lib.makeLibraryPath [vulkan-loader libglvnd]}";
    dontPatchELF = true;

    # Mods hook file-local functions by translation unit, which symgen only
    # recovers from DWARF. The debug info must not ship, since its paths
    # reference every build input, and the default strip list skips share/.
    cmakeBuildType = "RelWithDebInfo";
    separateDebugInfo = true;
    stripDebugList = lib.optionals stdenv.hostPlatform.isLinux ["share/${finalAttrs.pname}"];

    strictDeps = true;
    __structuredAttrs = true;

    installPhase =
      ''
        runHook preInstall
      ''
      + lib.optionalString stdenv.hostPlatform.isLinux ''
        mkdir -p $out/share/${finalAttrs.pname} $out/bin
        cp dusklight $out/share/${finalAttrs.pname}/dusklight
        cp -r ./res $out/share/${finalAttrs.pname}/res
        ln -s $out/share/${finalAttrs.pname}/dusklight $out/bin/dusklight

        install -Dm644 $src/platforms/freedesktop/dev.twilitrealm.dusk.desktop \
          $out/share/applications/dev.twilitrealm.dusk.desktop
        substituteInPlace $out/share/applications/dev.twilitrealm.dusk.desktop \
          --replace-fail "GenericName=Dusklight''\n" ""

        for size in 16 32 48 64 128 256 512 1024; do
          install -Dm644 $src/platforms/freedesktop/''${size}x''${size}/apps/dev.twilitrealm.dusk.png \
            $out/share/icons/hicolor/''${size}x''${size}/apps/dev.twilitrealm.dusk.png
        done
      ''
      + lib.optionalString stdenv.hostPlatform.isDarwin ''
        mkdir -p $out/Applications $out/bin
        mv Dusklight.app $out/Applications/Dusklight.app
        ln -s $out/Applications/Dusklight.app/Contents/MacOS/Dusklight $out/bin/dusklight
      ''
      + ''
        install -Dm644 -t $out/share/licenses/${finalAttrs.pname} $src/LICENSE.md
        install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/aurora $src/extern/aurora/LICENSE
      ''
      + lib.optionalString hasBorealis ''
        install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/borealis $src/extern/borealis/LICENSE
      ''
      + ''
        runHook postInstall
      '';

    passthru.updateScript = nix-update-script {
      extraArgs = ["--version=branch"];
    };

    meta =
      {
        homepage = "https://github.com/TwilitRealm/dusklight";
        description = "PC port of a classic adventure game";
        mainProgram = "dusklight";
        maintainers = with lib.maintainers; [sirius902];
        platforms = ["x86_64-linux" "aarch64-darwin"];
        sourceProvenance = [
          lib.sourceTypes.fromSource
          lib.sourceTypes.binaryNativeCode
        ];
        license = with lib.licenses; [
          # extern/aurora, extern/borealis
          mit
          # Dusklight
          cc0
          # Reverse engineering
          unfree
        ];
      }
      // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
        mainDarwinApp = "Dusklight.app";
      };
  })
