{
  stdenv,
  cmake,
  lsb-release,
  ninja,
  lib,
  fetchFromGitHub,
  fetchurl,
  copyDesktopItems,
  makeDesktopItem,
  python3,
  glew,
  boost,
  SDL2,
  SDL2_net,
  pkg-config,
  libGL,
  libpulseaudio,
  libpng,
  imagemagick,
  zenity,
  makeBinaryWrapper,
  darwin,
  libicns,
  libzip,
  nlohmann_json,
  fmt,
  pegtl,
  spdlog,
  fixDarwinDylibNames,
  applyPatches,
  libopus,
  opusfile,
  libogg,
  libvorbis,
  bzip2,
  libx11,
  sdl_gamecontrollerdb,
  nix-update-script,
  appName ? "soh",
  desktopName ? "Ship of Harkinian",
  hasAssetsLicense ? true,
  hasRandoLogic ? true,
}:
stdenv.mkDerivation (finalAttrs: let
  # The following would normally get fetched at build time, or a specific version is required
  dr_libs = fetchFromGitHub {
    owner = "mackron";
    repo = "dr_libs";
    rev = "da35f9d6c7374a95353fd1df1d394d44ab66cf01";
    hash = "sha256-ydFhQ8LTYDBnRTuETtfWwIHZpRciWfqGsZC6SuViEn0=";
  };

  imgui' = applyPatches {
    src = fetchFromGitHub {
      owner = "ocornut";
      repo = "imgui";
      tag = "v1.91.9b-docking";
      hash = "sha256-mQOJ6jCN+7VopgZ61yzaCnt4R1QLrW7+47xxMhFRHLQ=";
    };
    patches = [
      "${finalAttrs.src}/libultraship/cmake/dependencies/patches/imgui-fixes-and-config.patch"
    ];
  };

  libgfxd = fetchFromGitHub {
    owner = "glankk";
    repo = "libgfxd";
    rev = "008f73dca8ebc9151b205959b17773a19c5bd0da";
    hash = "sha256-AmHAa3/cQdh7KAMFOtz5TQpcM6FqO9SppmDpKPTjTt8=";
  };

  prism = fetchFromGitHub {
    owner = "KiritoDv";
    repo = "prism-processor";
    rev = "1de054450e7b3c5f777d2e3dfcb228ad120c329d";
    hash = "sha256-5MlscqbKlUm4nYW+Obf5KlnUdtHK/xlDUc4wxr52ySM=";
  };

  stb' = fetchurl {
    name = "stb_image.h";
    url = "https://raw.githubusercontent.com/nothings/stb/0bc88af4de5fb022db643c2d8e549a0927749354/stb_image.h";
    hash = "sha256-xUsVponmofMsdeLsI6+kQuPg436JS3PBl00IZ5sg3Vw=";
  };

  stormlib' = applyPatches {
    src = fetchFromGitHub {
      owner = "ladislav-zezula";
      repo = "StormLib";
      tag = "v9.25";
      hash = "sha256-HTi2FKzKCbRaP13XERUmHkJgw8IfKaRJvsK3+YxFFdc=";
    };
    patches = [
      "${finalAttrs.src}/libultraship/cmake/dependencies/patches/stormlib-optimizations.patch"
    ];
  };

  thread_pool = fetchFromGitHub {
    owner = "bshoshany";
    repo = "thread-pool";
    tag = "v4.1.0";
    hash = "sha256-zhRFEmPYNFLqQCfvdAaG5VBNle9Qm8FepIIIrT9sh88=";
  };

  monocypher = fetchFromGitHub {
    owner = "LoupVaillant";
    repo = "Monocypher";
    rev = "0d85f98c9d9b0227e42cf795cb527dff372b40a4";
    hash = "sha256-RrM8Ep/CM7U5Q4+4FAHfBknb6b0upohoiqy4f7eMye0=";
  };

  tinyxml2 = fetchFromGitHub {
    owner = "leethomason";
    repo = "tinyxml2";
    tag = "10.0.0";
    hash = "sha256-9xrpPFMxkAecg3hMHzzThuy0iDt970Iqhxs57Od+g2g=";
  };

  yaml-cpp = fetchFromGitHub {
    owner = "jbeder";
    repo = "yaml-cpp";
    tag = "yaml-cpp-0.9.0";
    hash = "sha256-+FOsPQY44h1g9tEw3O281LkiYKXdW2jnFKw+oTRkhGw=";
  };

  zlib' = fetchFromGitHub {
    owner = "madler";
    repo = "zlib";
    tag = "v1.3.1";
    hash = "sha256-TkPLWSN5QcPlL9D0kc/yhH0/puE9bFND24aj5NVDKYs=";
  };

  metalcpp = fetchFromGitHub {
    owner = "briaguya-ai";
    repo = "single-header-metal-cpp";
    tag = "macOS13_iOS16";
    hash = "sha256-CSYIpmq478bla2xoPL/cGYKIWAeiORxyFFZr0+ixd7I=";
  };

  rlsCmakeArgs = [
    "-DCMAKE_BUILD_TYPE=Release"
    (lib.cmakeFeature "FETCHCONTENT_TRY_FIND_PACKAGE_MODE" "ALWAYS")
    (lib.cmakeBool "CMAKE_FIND_PACKAGE_TARGETS_GLOBAL" true)
    (lib.cmakeBool "CMAKE_CXX_SCAN_FOR_MODULES" false)
    "-DCMAKE_C_COMPILER=\${CMAKE_C_COMPILER}"
    "-DCMAKE_CXX_COMPILER=\${CMAKE_CXX_COMPILER}"
    "-DCMAKE_AR=\${CMAKE_AR}"
    "-DCMAKE_RANLIB=\${CMAKE_RANLIB}"
  ];
in {
  pname = "shipwright";
  version = "9.3.3-unstable-2026-12-27";

  src = fetchFromGitHub {
    owner = "HarbourMasters";
    repo = "Shipwright";
    rev = "03946e7b925c273f109273d87333364616f8d35b";
    hash = "sha256-/5U15XiyXdVA+/mW7lp6210U6u8NuzROt1bMO+xMJvQ=";
    fetchSubmodules = true;
  };

  patches = [
    # macOS sandbox lacks sips/iconutil and fixup_bundle breaks Nix dylib paths.
    ./darwin-fixes.patch
  ];

  nativeBuildInputs =
    [
      cmake
      imagemagick
      ninja
      pkg-config
      python3
    ]
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      lsb-release
      copyDesktopItems
      makeBinaryWrapper
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      libicns
      darwin.signingUtils
      fixDarwinDylibNames
    ];

  buildInputs =
    [
      boost
      SDL2
      SDL2_net
      libpng
      libzip
      nlohmann_json
      spdlog
      libopus
      opusfile
      libogg
      libvorbis
      bzip2
    ]
    ++ lib.optionals hasRandoLogic [
      fmt
      pegtl
    ]
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      libGL
      libpulseaudio
      libx11
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      glew
    ];

  cmakeFlags =
    [
      (lib.cmakeBool "NON_PORTABLE" true)
      (lib.cmakeFeature "CMAKE_INSTALL_PREFIX" "${placeholder "out"}/share/${finalAttrs.pname}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_DR_LIBS" "${dr_libs}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_IMGUI" "${imgui'}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_LIBGFXD" "${libgfxd}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_PRISM" "${prism}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_STORMLIB" "${stormlib'}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_THREADPOOL" "${thread_pool}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_MONOCYPHER" "${monocypher}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_TINYXML2" "${tinyxml2}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_YAML-CPP" "${yaml-cpp}")
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_METALCPP" "${metalcpp}")
    ]
    ++ lib.optionals stdenv.cc.isClang [
      # Upstream is C++20 but ships no module units, and clang-scan-deps
      # interprets argv instead of exec'ing the cc wrapper, so the wrapper's
      # libc++ -isystem never applies and scanning fails on <cstdlib>.
      # TODO(Sirius902) Drop once nixpkgs' scanner picks that up.
      (lib.cmakeBool "CMAKE_CXX_SCAN_FOR_MODULES" false)
    ];

  env.NIX_CFLAGS_COMPILE = lib.optionalString stdenv.hostPlatform.isDarwin "-Wno-int-conversion -Wno-implicit-int -Wno-elaborated-enum-base";

  strictDeps = true;
  __structuredAttrs = true;

  dontAddPrefix = true;

  # Upstream passes non-literal format strings to printf-style calls.
  hardeningDisable = ["format"];

  preConfigure = ''
    # libultraship downloads stb_image.h at configure time unless the build
    # tree already holds a copy matching its pinned hash.
    install -Dm644 ${stb'} build/_deps/stb/stb_image.h

    # zlib's CMakeLists renames zconf.h inside its source dir at configure
    # time, so it cannot be used directly from the read-only store.
    cp -r --no-preserve=mode ${zlib'} zlib-src
    cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_ZLIB=$PWD/zlib-src")
  '';

  postPatch =
    ''
      gitCommitHash="${
        if (finalAttrs.src.tag or null) == null
        then lib.substring 0 7 finalAttrs.src.rev
        else "$(cat GIT_COMMIT_HASH)"
      }"
      substituteInPlace soh/src/boot/build.c.in \
        --replace-fail "@CMAKE_PROJECT_GIT_BRANCH@" "" \
        --replace-fail "@CMAKE_PROJECT_GIT_COMMIT_HASH@" "$gitCommitHash" \
        --replace-fail "@CMAKE_PROJECT_GIT_COMMIT_TAG@" "${lib.optionalString ((finalAttrs.src.tag or null) != null) finalAttrs.src.tag}"
    ''
    + lib.optionalString hasRandoLogic ''
      # ExternalProject_Add drops parent cmakeFlags; imported targets need global
      # scope because RandoLogicScript calls FetchContent inside subdirs whose
      # targets sibling subdirs link.
      substituteInPlace soh/soh/Enhancements/randomizer/logic/cmake/RandoLogic.cmake \
        --replace-fail '"-DCMAKE_BUILD_TYPE=Release"' \
        '${lib.concatMapStringsSep " " (arg: ''"${arg}"'') rlsCmakeArgs}'

      # The soh transpiler never emits rls_match.h; leaving it in OUTPUT makes
      # ninja re-run codegen and relink soh during installPhase.
      substituteInPlace soh/soh/Enhancements/randomizer/logic/cmake/RandoLogic.cmake \
        --replace-fail '"''${RLS_OUTPUT_DIR}/rls_match.h"' ""
    '';

  postBuild = ''
    cp ${sdl_gamecontrollerdb}/share/gamecontrollerdb.txt gamecontrollerdb.txt
    cmake --build . --target GenerateSohOtr
  '';

  postInstall =
    ''
      # Vendored dependency headers and static libs; not part of the package.
      rm -r $out/share/${finalAttrs.pname}/{include,lib} $out/lib $out/include
    ''
    + lib.optionalString stdenv.hostPlatform.isLinux ''
      mkdir -p $out/bin $out/share/icons/hicolor/512x512/apps
      ln -s $out/share/${finalAttrs.pname}/soh.elf $out/bin/${appName}
      magick ../soh/macosx/sohIcon.png -resize 512x512 $out/share/icons/hicolor/512x512/apps/${appName}.png
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      # Recreate the macOS bundle (without using cpack)
      # We mirror the structure of the bundle distributed by the project

      mkdir -p $out/Applications/${appName}.app/Contents $out/bin
      install -Dm644 $src/soh/macosx/Info.plist.in $out/Applications/${appName}.app/Contents/Info.plist
      substituteInPlace $out/Applications/${appName}.app/Contents/Info.plist \
        --replace-fail "@CMAKE_PROJECT_VERSION@" "${finalAttrs.version}"

      # The install prefix is $out/share/${finalAttrs.pname} and upstream installs to
      # DESTINATION ../MacOS and ../Resources, which lands them in $out/share.
      mv $out/share/MacOS $out/Applications/${appName}.app/Contents/MacOS
      ln -s $out/Applications/${appName}.app/Contents/MacOS/soh $out/bin/${appName}

      # The install prefix contains all resources that are in "Resources" in
      # the official bundle. We move them to the right place and symlink them
      # back, as that's where the game expects them.
      mv $out/share/Resources $out/Applications/${appName}.app/Contents/Resources
      mv $out/share/${finalAttrs.pname}/* $out/Applications/${appName}.app/Contents/Resources
      rm -rf $out/share/${finalAttrs.pname}
      ln -s $out/Applications/${appName}.app/Contents/Resources $out/share/${finalAttrs.pname}

      install -Dm644 ./macosx/soh.icns $out/Applications/${appName}.app/Contents/Resources/soh.icns

      # TODO(Sirius902) Drop once upstream's macOS bundle install places gamecontrollerdb.txt in Resources.
      install -Dm644 ${sdl_gamecontrollerdb}/share/gamecontrollerdb.txt \
        $out/Applications/${appName}.app/Contents/Resources/gamecontrollerdb.txt
    ''
    + ''
      # TODO(Sirius902) Uncomment when upstream adds a root LICENSE file.
      # install -Dm644 -t $out/share/licenses/${finalAttrs.pname} ../LICENSE
      test ! -f ../LICENSE && test ! -f ../LICENSE.md \
        || (echo "upstream LICENSE exists now, install it!" && false)

      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/torch ../torch/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/libgfxd ${libgfxd}/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/libultraship ../libultraship/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/thread_pool ${thread_pool}/LICENSE.txt
    ''
    + lib.optionalString hasRandoLogic ''
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/ShipOfHarkinian-RandoLogic ../soh/soh/Enhancements/randomizer/logic/LICENSE
    ''
    + lib.optionalString hasAssetsLicense ''
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname} ../ASSETS-LICENSE.md ../CREDITS.md
    '';

  preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
    wrapProgram $out/share/${finalAttrs.pname}/soh.elf --prefix PATH ":" ${lib.makeBinPath [zenity]}
  '';

  # Upstream bundles thousands of asset descriptors; default strip and signing
  # hooks fork per file across them.
  stripDebugList =
    if stdenv.hostPlatform.isDarwin
    then ["Applications/${appName}.app/Contents/MacOS"]
    else ["share/${finalAttrs.pname}"];
  stripExclude = lib.optionals stdenv.hostPlatform.isLinux ["*.yml"];
  separateDebugInfo = true;

  postFixup = lib.optionalString stdenv.hostPlatform.isDarwin ''
    sign $out/Applications/${appName}.app/Contents/MacOS/soh
  '';

  desktopItems = [
    (makeDesktopItem {
      name = appName;
      icon = appName;
      exec = appName;
      comment = finalAttrs.meta.description;
      inherit desktopName;
      categories = ["Game"];
    })
  ];

  passthru.updateScript = nix-update-script {
    extraArgs = [
      "--version=branch"
      "--version-regex=([0-9].*)"
    ];
  };

  meta =
    {
      homepage = "https://github.com/HarbourMasters/Shipwright";
      description = "PC port of Ocarina of Time with modern controls, widescreen, high-resolution, and more";
      mainProgram = appName;
      platforms = lib.platforms.linux ++ lib.platforms.darwin;
      maintainers = with lib.maintainers; [sirius902];
      license = with lib.licenses;
        [
          # torch, libultraship
          mit
          # Ship of Harkinian itself
          unfree
        ]
        # Contributor assets
        ++ lib.optional hasAssetsLicense cc-by-nc-40;
    }
    // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
      mainDarwinApp = "${appName}.app";
    };
})
