{
  lib,
  fetchFromGitHub,
  fetchpatch,
  stdenv,
  ensureNewerSourcesForZipFilesHook,
  python3,
  pkg-config,
  wafHook,
  SDL2,
  libx11,
  freetype,
  opusfile,
  libopus,
  libogg,
  libvorbis,
  libmpg123,
  bzip2,
  hlsdk-portable,
  makeWrapper,
  nix-update-script,
  # Options
  sdks ? [hlsdk-portable],
  buildServer ? false,
}: let
  exe =
    if buildServer
    then "xash"
    else "xash3d";
in
  stdenv.mkDerivation (finalAttrs: {
    pname =
      if buildServer
      then "xash-dedicated"
      else "xash3d-fwgs";
    version = "0-unstable-2026-12-18";

    src = fetchFromGitHub {
      owner = "FWGS";
      repo = "xash3d-fwgs";
      rev = "8bf7e770d8ca5d78392c5f7543dfbbd4a390ad3c";
      hash = "sha256-31PnaXxZPNvQ+C4unzxnTzQ+4LORgf72YFFYYxL2OyE=";
      postCheckout = ''
        cd $out/3rdparty
        git submodule update --init --recursive \
          MultiEmulator extras/xash-extras freevgui gl-wes-v2 gl4es/gl4es \
          libbacktrace/libbacktrace library_suffix maintui mainui mbedtls \
          nanogl
      '';
    };

    patches = [
      # TODO(Sirius902) Drop once upstream defines CL_IsFileRequested (broken in fd230fdb42).
      (fetchpatch {
        name = "revert-unrequested-file-check.patch";
        url = "https://github.com/FWGS/xash3d-fwgs/commit/fd230fdb42aa17b09280fc0b9aed3578d581f912.diff";
        revert = true;
        hash = "sha256-/ae0Wtz3Cdry0crGxzpNeMnI+ENMcR/jY/ONzgddjpQ=";
      })
    ];

    nativeBuildInputs = [
      ensureNewerSourcesForZipFilesHook
      python3
      pkg-config
      wafHook
      makeWrapper
    ];

    buildInputs =
      lib.optionals (!buildServer) [
        freetype
        opusfile
        libopus
        libogg
        libvorbis
        libmpg123
        bzip2
        SDL2
      ]
      ++ lib.optionals (!buildServer && stdenv.hostPlatform.isLinux) [
        libx11
      ];

    strictDeps = true;
    __structuredAttrs = true;

    dontAddPrefix = true;

    wafConfigureFlags =
      [
        "-T"
        "release"
      ]
      ++ lib.optionals buildServer [
        "-d"
      ]
      ++ lib.optionals (!buildServer) [
        "--sdl-use-pkgconfig"
      ]
      ++ lib.optionals stdenv.hostPlatform.is64bit ["-8"];

    wafInstallFlags = ["--destdir=${placeholder "out"}/lib/${finalAttrs.pname}"];

    postInstall =
      ''
        mkdir -p $out/bin
        makeWrapper $out/lib/${finalAttrs.pname}/${exe} $out/bin/${exe} \
          --set XASH3D_RODIR $out/lib/${finalAttrs.pname} \
          --run 'export XASH3D_BASEDIR="''${XASH3D_BASEDIR:-$HOME/.xash3d/}"' \
          --prefix ${
          if stdenv.hostPlatform.isDarwin
          then "DYLD_LIBRARY_PATH"
          else "LD_LIBRARY_PATH"
        } : "$out/lib/${finalAttrs.pname}"
      ''
      + lib.concatLines (lib.map (sdk:
          ''
            cp -TR --no-preserve=mode "${sdk}/lib/${sdk.pname}/${sdk.modDir}" "$out/lib/${finalAttrs.pname}/${sdk.modDir}"
          ''
          + lib.optionalString buildServer ''
            rm -rf "$out/lib/${finalAttrs.pname}/${sdk.modDir}/cl_dlls"
          '')
        sdks);

    passthru.updateScript = nix-update-script {
      extraArgs = [
        "--version=branch"
        "--version-regex=(0-unstable-.*)"
      ];
    };

    meta = {
      homepage = "https://github.com/FWGS/xash3d-fwgs";
      description = "Xash3D FWGS engine";
      license = lib.licenses.gpl3Plus;
      platforms = lib.platforms.linux ++ lib.platforms.darwin;
      maintainers = with lib.maintainers; [sirius902];
      mainProgram = exe;
    };
  })
