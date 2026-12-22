{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  gettext,
  qt6Packages,
  boost,
  fmt,
  icu,
  libloot,
  libx11,
  minizip-ng,
  ogdf,
  spdlog,
  tbb,
  tomlplusplus,
  withDocs ? true,
  python3Packages,
  gtest,
  glibcLocales,
  writableTmpDirAsHomeHook,
  nix-update-script,
}: let
  valveFileVdfTag = "v1.1.1";
  valveFileVdf = fetchFromGitHub {
    owner = "TinyTinni";
    repo = "ValveFileVDF";
    tag = valveFileVdfTag;
    hash = "sha256-s7wyHIcqMDHTSudIgy/bzZixQCL/T+ziFQxZh8w15uE=";
  };

  testingPluginsTag = "1.6.2";
  testingPlugins = fetchFromGitHub {
    owner = "Ortham";
    repo = "testing-plugins";
    tag = testingPluginsTag;
    hash = "sha256-3Aa98EwqpuGA3YlsRF8luWzXVEFO/rs6JXisXdLyIK4=";
  };
in
  stdenv.mkDerivation (finalAttrs: {
    pname = "loot";
    version = "0.29.2";

    src = fetchFromGitHub {
      owner = "loot";
      repo = "loot";
      tag = finalAttrs.version;
      hash = "sha256-lZWGNj8Wsi/l4GnJsggl/trovQZf4XJUfVJrT3PYsvY=";
    };

    nativeBuildInputs =
      [
        cmake
        ninja
        gettext
        qt6Packages.wrapQtAppsHook
      ]
      ++ lib.optionals withDocs [
        python3Packages.sphinx
        python3Packages.sphinx-rtd-theme
      ];

    buildInputs = [
      boost
      fmt
      icu
      libloot
      libx11
      minizip-ng
      ogdf
      qt6Packages.qtbase
      qt6Packages.qtsvg
      qt6Packages.qtwayland
      spdlog
      tbb
      tomlplusplus
    ];

    nativeCheckInputs =
      [
        writableTmpDirAsHomeHook
      ]
      ++ lib.optionals stdenv.hostPlatform.isGnu [
        glibcLocales
      ];

    checkInputs = [
      gtest
    ];

    strictDeps = true;
    __structuredAttrs = true;

    postPatch = ''
      grep -qF "ValveFileVDF/archive/refs/tags/${valveFileVdfTag}.tar.gz" CMakeLists.txt \
        || { echo "error: ValveFileVDF pin in package.nix does not match CMakeLists.txt" >&2; exit 1; }
      grep -qF "testing-plugins/archive/${testingPluginsTag}.tar.gz" cmake/tests.cmake \
        || { echo "error: testing-plugins pin in package.nix does not match cmake/tests.cmake" >&2; exit 1; }

      # Upstream generates icon.ico with svg_to_ico (not in nixpkgs); embed the SVG directly.
      substituteInPlace resources/resources.qrc \
        --replace-fail '<file alias="icons/loot.ico">../build/icon/icon.ico</file>' '<file>icons/loot.svg</file>'
      substituteInPlace src/gui/qt/main_window.cpp \
        --replace-fail 'QIcon(":/icons/loot.ico")' 'QIcon(":/icons/loot.svg")'

      # Match the installed desktop entry ID for Wayland app_id lookup.
      substituteInPlace src/gui/qt/main.cpp \
        --replace-fail 'QApplication app(argc, argv);' 'QApplication app(argc, argv);
        QGuiApplication::setDesktopFileName("io.github.loot.loot");'

      substituteInPlace src/gui/state/loot_settings.h \
        --replace-fail 'bool enableLootUpdateCheck_{true};' 'bool enableLootUpdateCheck_{false};'
      substituteInPlace src/tests/gui/state/loot_settings_test.h \
        --replace-fail 'EXPECT_TRUE(settings_.isLootUpdateCheckEnabled());' 'EXPECT_FALSE(settings_.isLootUpdateCheckEnabled());'

      # fetchFromGitHub strips .git, so getLootRevision() is "unknown"; skip
      # commit-date API requests when the version already matches the latest tag.
      substituteInPlace src/gui/qt/tasks/check_for_update_task.cpp \
        --replace-fail 'if (comparisonResult > 0) {' 'if (comparisonResult > 0 || getLootRevision() == "unknown") {'

      # nixpkgs' minizip-ng enables OpenSSL, adding a 40-byte SHA-256 extra field per archived file.
      substituteInPlace src/tests/gui/backup_test.h \
        --replace-fail 'auto expectedSize = 440;' 'auto expectedSize = 520;'
    '';

    cmakeFlags = [
      (lib.cmakeBool "Boost_USE_STATIC_LIBS" false)
      (lib.cmakeBool "LOOT_BUILD_TESTS" finalAttrs.finalPackage.doCheck)
      (lib.cmakeFeature "FETCHCONTENT_SOURCE_DIR_VALVEFILEVDF" "${valveFileVdf}")
    ];

    preConfigure = lib.optionalString finalAttrs.finalPackage.doCheck ''
      cp -r --no-preserve=mode ${testingPlugins} testing-plugins
      cmakeFlags+=("-DFETCHCONTENT_SOURCE_DIR_TESTING-PLUGINS=$PWD/testing-plugins")
    '';

    postBuild =
      ''
        for po in ../resources/l10n/*/LC_MESSAGES/loot.po; do
          lang="$(basename "$(dirname "$(dirname "$po")")")"
          mkdir -p "locale/$lang/LC_MESSAGES"
          msgfmt "$po" -o "locale/$lang/LC_MESSAGES/loot.mo"
        done
      ''
      + lib.optionalString withDocs ''
        sphinx-build -b html -d "$TMPDIR/doctrees" ../docs docs-html
      '';

    doCheck = true;

    installPhase =
      ''
        runHook preInstall

        install -Dm755 LOOT $out/bin/LOOT
        install -Dm644 ../resources/linux/io.github.loot.loot.desktop \
          $out/share/applications/io.github.loot.loot.desktop
        install -Dm644 ../resources/linux/io.github.loot.loot.metainfo.xml \
          $out/share/metainfo/io.github.loot.loot.metainfo.xml
        install -Dm644 ../resources/icons/loot.svg \
          $out/share/icons/hicolor/scalable/apps/io.github.loot.loot.svg
        install -Dm644 ../LICENSE $out/share/licenses/${finalAttrs.pname}/LICENSE

        mkdir -p $out/share/locale
        cp -r locale/. $out/share/locale/
      ''
      + lib.optionalString withDocs ''
        mkdir -p $out/share/doc/${finalAttrs.pname}
        cp -r docs-html/. $out/share/doc/${finalAttrs.pname}/
        rm -f $out/share/doc/${finalAttrs.pname}/.buildinfo
      ''
      + ''
        runHook postInstall
      '';

    passthru.updateScript = nix-update-script {};

    meta = {
      description = "Load order optimisation tool for Starfield and some Elder Scrolls and Fallout games";
      homepage = "https://loot.github.io";
      changelog = "https://github.com/loot/loot/releases/tag/${finalAttrs.src.tag}";
      license = lib.licenses.gpl3Plus;
      mainProgram = "LOOT";
      maintainers = with lib.maintainers; [sirius902];
      platforms = lib.platforms.linux;
    };
  })
