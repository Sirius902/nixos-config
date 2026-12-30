{
  lib,
  stdenv,
  fetchurl,
  fetchFromGitHub,
  binutils-unwrapped,
  gtk3,
  p7zip,
  python3,
  runCommand,
  copyDesktopItems,
  makeDesktopItem,
  makeBinaryWrapper,
  wrapGAppsHook3,
  _experimental-update-script-combinators,
  nix-update-script,
  taglistsFn ? lib.id,
  withPdfViewer ? false,
}: let
  taglists = taglistsFn (lib.mapAttrs (_: fetchurl) (
    builtins.fromJSON (builtins.readFile ./taglists.json)
  ));

  python = python3.withPackages (ps:
    (with ps; [
      wxpython
      chardet
      lz4
      pyyaml
      vdf
      lxml
      packaging
      pyfiglet
      requests
      send2trash
      websocket-client
      reflink
    ])
    ++ lib.optional withPdfViewer ps.pymupdf);
in
  stdenv.mkDerivation (finalAttrs: {
    pname = "wrye-bash";
    version = "315-unstable-2026-12-30";

    src = fetchFromGitHub {
      owner = "wrye-bash";
      repo = "wrye-bash";
      rev = "fc35532522774dae6d2f0fc90900600b8163004f";
      hash = "sha256-0/B+3oHIeTV2XQDo5YCX5Me0GKt9T9Lgqlvag4duE5I=";
    };

    patches = [
      # https://aur.archlinux.org/cgit/aur.git/plain/0001-Make-BashBugDump-work-globally.patch?h=wrye-bash
      ./0001-Make-BashBugDump-work-globally.patch
      ./0002-Don-t-use-internet-in-helpers-utils.py.patch
      ./0003-Write-bash_default.ini-to-config-directory.patch
      # FUTURE(Sirius902) Add patch for `bash.ini` paths?
    ];

    # Keep patch offsets from copying *.orig backups into $out.
    patchFlags = ["-p1" "--no-backup-if-mismatch"];

    nativeBuildInputs = [
      copyDesktopItems
      makeBinaryWrapper
      python
      wrapGAppsHook3
    ];

    buildInputs = [
      gtk3
      python
    ];

    dontWrapGApps = true;

    strictDeps = true;
    __structuredAttrs = true;

    postPatch = ''
      substituteInPlace Mopy/bash/basher/constants.py \
        --replace-fail "'bash.update_check.enabled': True" "'bash.update_check.enabled': False"
    '';

    buildPhase = ''
      runHook preBuild

      ${python.interpreter} scripts/compile_l10n.py

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      mkdir -p $out/{bin,share/${finalAttrs.pname}}

      cp -r Mopy $out/share/${finalAttrs.pname}/
      rm -r $out/share/${finalAttrs.pname}/Mopy/bash/compiled
      rm -r $out/share/${finalAttrs.pname}/Mopy/bash/tests

      # Only the .mo files matter for an end-user build
      rm $out/share/${finalAttrs.pname}/Mopy/bash/l10n/*.po
      rm $out/share/${finalAttrs.pname}/Mopy/bash/l10n/template.pot

      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (
          game: taglist: "install -Dm644 ${taglist} $out/share/${finalAttrs.pname}/Mopy/taglists/${game}/taglist.yaml"
        )
        taglists)}

      ${python.interpreter} -m compileall -q -j $NIX_BUILD_CORES $out/share/${finalAttrs.pname}/Mopy/bash

      install -Dm644 Mopy/bash/images/bash.svg $out/share/icons/hicolor/scalable/apps/${finalAttrs.pname}.svg

      install -Dm644 LICENSE.md $out/share/licenses/${finalAttrs.pname}/LICENSE.md
      install -Dm644 Mopy/LICENSE-THIRD-PARTY $out/share/licenses/${finalAttrs.pname}/LICENSE-THIRD-PARTY

      runHook postInstall
    '';

    preFixup = ''
      makeBinaryWrapper ${python.interpreter} $out/bin/${finalAttrs.pname} \
        --prefix PATH : ${lib.makeBinPath [binutils-unwrapped p7zip]} \
        --add-flag "$out/share/${finalAttrs.pname}/Mopy/Wrye Bash Launcher.pyw" \
        "''${gappsWrapperArgs[@]}"
    '';

    desktopItems = [
      (makeDesktopItem {
        name = "wrye-bash";
        desktopName = "Wrye Bash";
        icon = "wrye-bash";
        exec = "wrye-bash";
        type = "Application";
        comment = finalAttrs.meta.description;
        categories = [
          "System"
          "FileTools"
          "FileManager"
          "X-ModManager"
        ];
      })
    ];

    passthru = {
      updateScript = _experimental-update-script-combinators.sequence [
        (nix-update-script {
          extraArgs = [
            "--version=branch"
            "--version-regex=v(.*)"
          ];
        })
        {
          command = [./update-taglists.py];
          supportedFeatures = [];
        }
      ];

      tests.smoke =
        runCommand "wrye-bash-smoke-test" {
          nativeBuildInputs = [finalAttrs.finalPackage];
        } ''
          wb="$(command -v wrye-bash)"
          "$wb" --help >/dev/null

          LC_ALL=C grep -aqF "GDK_PIXBUF_MODULE_FILE" "$wb"
          LC_ALL=C grep -aqF "librsvg" "$wb"
          LC_ALL=C grep -aqF "gsettings-schemas" "$wb"
          LC_ALL=C grep -aqF "GIO_EXTRA_MODULES" "$wb"

          export HOME="$TMPDIR/home"
          export XDG_CACHE_HOME="$TMPDIR/cache"
          export XDG_CONFIG_HOME="$TMPDIR/config"
          mkdir -p "$HOME"

          # Headless launch exits at wx display init after early boot and game detection.
          env -u PATH -u DISPLAY -u WAYLAND_DISPLAY \
            -u GDK_PIXBUF_MODULE_FILE -u GIO_EXTRA_MODULES \
            -u XDG_DATA_DIRS -u GSETTINGS_SCHEMA_DIR -u GTK_PATH \
            "$wb" || true

          bugdump="$XDG_CACHE_HOME/wrye-bash/BashBugDump.log"
          test -s "$bugdump"
          grep -qF "Using Wrye Bash Version" "$bugdump"
          grep -qF "Searching for game to manage:" "$bugdump"
          grep -qF "wxPython version:" "$bugdump"
          ! grep -qF "strings not found" "$bugdump"
          ! grep -qF "Traceback" "$bugdump"

          test -s "$XDG_CONFIG_HOME/wrye-bash/bash_default.ini"

          touch "$out"
        '';
    };

    meta = {
      homepage = "https://github.com/wrye-bash/wrye-bash";
      description = "Swiss army knife for modding Bethesda games";
      mainProgram = "wrye-bash";
      license = lib.licenses.gpl3Only;
      platforms = lib.platforms.linux;
      maintainers = with lib.maintainers; [sirius902];
    };
  })
