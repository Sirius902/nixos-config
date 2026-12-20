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
  tinyxml-2,
  spdlog,
  writeTextFile,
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

  monocypher = fetchFromGitHub {
    owner = "LoupVaillant";
    repo = "Monocypher";
    rev = "0d85f98c9d9b0227e42cf795cb527dff372b40a4";
    hash = "sha256-RrM8Ep/CM7U5Q4+4FAHfBknb6b0upohoiqy4f7eMye0=";
  };

  prism = fetchFromGitHub {
    owner = "KiritoDv";
    repo = "prism-processor";
    rev = "1de054450e7b3c5f777d2e3dfcb228ad120c329d";
    hash = "sha256-5MlscqbKlUm4nYW+Obf5KlnUdtHK/xlDUc4wxr52ySM=";
  };

  stb_impl = writeTextFile {
    name = "stb_impl.c";
    text = ''
      #define STB_IMAGE_IMPLEMENTATION
      #include "stb_image.h"
    '';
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

  metalcpp = fetchFromGitHub {
    owner = "briaguya-ai";
    repo = "single-header-metal-cpp";
    tag = "macOS13_iOS16";
    hash = "sha256-CSYIpmq478bla2xoPL/cGYKIWAeiORxyFFZr0+ixd7I=";
  };
in {
  pname = "2ship2harkinian";
  version = "5.0.1-unstable-2026-12-01";

  src = fetchFromGitHub {
    owner = "HarbourMasters";
    repo = "2ship2harkinian";
    rev = "99a989d7a697ee551b2ba8bcc12f6624ad2eabf0";
    hash = "sha256-WyjXZwnRUSvrD51lQGnXEcAJwg5sMMA/88RKjeA9Xuc=";
    fetchSubmodules = true;
  };

  patches = [
    # macOS sandbox lacks sips/iconutil and fixup_bundle breaks Nix dylib paths.
    ./darwin-fixes.patch
    # Nix sandbox has no network access to download stb_image.h at configure time.
    ./disable-downloading-stb_image.patch
    # 5.1.0 renamed object_fz assets without bumping major; check minor too so
    # outdated mm.o2r archives trigger re-extraction instead of segfaulting.
    ./verify-archive-minor-version.patch
  ];

  nativeBuildInputs =
    [
      cmake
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
      imagemagick
      libicns
      darwin.signingUtils
      fixDarwinDylibNames
    ];

  buildInputs =
    [
      boost
      SDL2
      libpng
      libzip
      nlohmann_json
      tinyxml-2
      spdlog
      libopus
      opusfile
      libogg
      libvorbis
      bzip2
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
      (lib.cmakeBool "FETCHCONTENT_FULLY_DISCONNECTED" true)
      (lib.cmakeFeature "CMAKE_INSTALL_PREFIX" "${placeholder "out"}/share/${finalAttrs.pname}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_DR_LIBS" "${dr_libs}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_IMGUI" "${imgui'}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_LIBGFXD" "${libgfxd}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_MONOCYPHER" "${monocypher}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_PRISM" "${prism}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_STORMLIB" "${stormlib'}")
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_THREADPOOL" "${thread_pool}")
      (lib.cmakeFeature "OPUS_INCLUDE_DIR" "${lib.getDev libopus}/include/opus")
      (lib.cmakeFeature "OPUSFILE_INCLUDE_DIR" "${lib.getDev opusfile}/include/opus")
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_METALCPP" "${metalcpp}")
    ];

  env.NIX_CFLAGS_COMPILE = lib.optionalString stdenv.hostPlatform.isDarwin "-Wno-int-conversion -Wno-implicit-int -Wno-elaborated-enum-base";

  strictDeps = true;
  __structuredAttrs = true;

  dontAddPrefix = true;

  # Upstream passes non-literal format strings to printf-style calls.
  hardeningDisable = ["format"];

  preConfigure = ''
    mkdir stb
    cp ${stb'} ./stb/${stb'.name}
    cp ${stb_impl} ./stb/${stb_impl.name}
    substituteInPlace libultraship/cmake/dependencies/common.cmake \
      --replace-fail "\''${STB_DIR}" "$(readlink -f ./stb)"
  '';

  postPatch = ''
    substituteInPlace mm/src/boot/build.c.in \
      --replace-fail "@CMAKE_PROJECT_GIT_BRANCH@" "" \
      --replace-fail "@CMAKE_PROJECT_GIT_COMMIT_HASH@" "${lib.substring 0 7 finalAttrs.src.rev}" \
      --replace-fail "@CMAKE_PROJECT_GIT_COMMIT_TAG@" ""
  '';

  postBuild = ''
    cp ${sdl_gamecontrollerdb}/share/gamecontrollerdb.txt gamecontrollerdb.txt
    cmake --build . --target Generate2ShipOtr
  '';

  postInstall =
    ''
      # Vendored dependency headers and static libs; not part of the package.
      rm -r $out/share/${finalAttrs.pname}/{include,lib}
    ''
    + lib.optionalString stdenv.hostPlatform.isLinux ''
      mkdir -p $out/bin
      ln -s $out/share/${finalAttrs.pname}/2s2h.elf $out/bin/2s2h
      install -Dm644 ../mm/linux/2s2hIcon.png $out/share/icons/hicolor/512x512/apps/2s2h.png
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      # Recreate the macOS bundle (without using cpack)
      # We mirror the structure of the bundle distributed by the project

      mkdir -p $out/Applications/2s2h.app/Contents $out/bin
      install -Dm644 $src/mm/macosx/Info.plist.in $out/Applications/2s2h.app/Contents/Info.plist
      substituteInPlace $out/Applications/2s2h.app/Contents/Info.plist \
        --replace-fail "@CMAKE_PROJECT_VERSION@" "${finalAttrs.version}"

      # The install prefix is $out/share/${finalAttrs.pname} and upstream installs
      # to DESTINATION ../MacOS and ../Resources, landing them in $out/share.
      mv $out/share/MacOS $out/Applications/2s2h.app/Contents/MacOS
      ln -s $out/Applications/2s2h.app/Contents/MacOS/2s2h $out/bin/2s2h

      # The install prefix contains all resources that are in "Resources" in
      # the official bundle. We move them to the right place and symlink them
      # back, as that's where the game expects them.
      mv $out/share/Resources $out/Applications/2s2h.app/Contents/Resources
      mv $out/share/${finalAttrs.pname}/* $out/Applications/2s2h.app/Contents/Resources
      rm -rf $out/share/${finalAttrs.pname}
      ln -s $out/Applications/2s2h.app/Contents/Resources $out/share/${finalAttrs.pname}

      install -Dm644 ./macosx/2s2h.icns $out/Applications/2s2h.app/Contents/Resources/2s2h.icns

      # TODO(Sirius902) Drop once upstream's macOS bundle install places gamecontrollerdb.txt in Resources.
      install -Dm644 ${sdl_gamecontrollerdb}/share/gamecontrollerdb.txt \
        $out/Applications/2s2h.app/Contents/Resources/gamecontrollerdb.txt
    ''
    + ''
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname} ../LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/OTRExporter ../OTRExporter/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/ZAPDTR ../ZAPDTR/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/libgfxd ${libgfxd}/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/libultraship ../libultraship/LICENSE
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname}/thread_pool ${thread_pool}/LICENSE.txt
    '';

  preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
    wrapProgram $out/share/${finalAttrs.pname}/2s2h.elf --prefix PATH ":" ${lib.makeBinPath [zenity]}
  '';

  # Upstream bundles thousands of asset descriptors; default strip and signing
  # hooks fork per file across them.
  stripDebugList =
    if stdenv.hostPlatform.isDarwin
    then ["Applications/2s2h.app/Contents/MacOS"]
    else ["share/${finalAttrs.pname}"];
  stripExclude = lib.optionals stdenv.hostPlatform.isLinux ["*.xml"];
  separateDebugInfo = true;

  postFixup = lib.optionalString stdenv.hostPlatform.isDarwin ''
    sign $out/Applications/2s2h.app/Contents/MacOS/2s2h
  '';

  desktopItems = [
    (makeDesktopItem {
      name = "2s2h";
      icon = "2s2h";
      exec = "2s2h";
      comment = finalAttrs.meta.description;
      desktopName = "2 Ship 2 Harkinian";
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
      homepage = "https://github.com/HarbourMasters/2ship2harkinian";
      description = "PC port of Majora's Mask with modern controls, widescreen, high-resolution, and more";
      mainProgram = "2s2h";
      platforms = lib.platforms.linux ++ lib.platforms.darwin;
      maintainers = with lib.maintainers; [sirius902];
      license = with lib.licenses; [
        # OTRExporter, OTRGui, ZAPDTR, libultraship
        mit
        # 2 Ship 2 Harkinian
        cc0
        # Reverse engineering
        unfree
      ];
    }
    // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
      mainDarwinApp = "2s2h.app";
    };
})
