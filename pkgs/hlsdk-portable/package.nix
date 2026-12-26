{
  lib,
  fetchFromGitHub,
  stdenv,
  wafHook,
  python3,
  nix-update-script,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "hlsdk-portable";
  version = "0-unstable-2026-12-24";

  src = fetchFromGitHub {
    owner = "FWGS";
    repo = "hlsdk-portable";
    fetchSubmodules = true;
    rev = "7e48ed44f9283457b1e5521bd50338bc441aa412";
    hash = "sha256-WPUb7qkA9bce7GuANCN0ptFTKVX9W1FVLs2kAvKomNM=";
  };

  nativeBuildInputs = [
    python3
    wafHook
  ];

  strictDeps = true;
  __structuredAttrs = true;

  dontAddPrefix = true;

  wafConfigureFlags = ["-T" "release"] ++ lib.optionals stdenv.hostPlatform.is64bit ["-8"];

  wafInstallFlags = ["--destdir=${placeholder "out"}/lib/${finalAttrs.pname}"];

  passthru = {
    modDir = "valve";

    updateScript = nix-update-script {
      extraArgs = [
        "--version=branch"
        "--version-regex=(0-unstable-.*)"
      ];
    };
  };

  meta = {
    homepage = "https://github.com/FWGS/hlsdk-portable";
    description = "Portable crossplatform Half-Life SDK for GoldSource and Xash3D engines";
    license = lib.licenses.unfree;
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
    maintainers = with lib.maintainers; [sirius902];
  };
})
