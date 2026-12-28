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
  version = "0-unstable-2026-12-28";

  src = fetchFromGitHub {
    owner = "FWGS";
    repo = "hlsdk-portable";
    fetchSubmodules = true;
    rev = "1db250cfe37e5c4ade9405b236de33ce1db6d17e";
    hash = "sha256-GFZE4YBkOGD8MY1YMo5DgErIxuasjhlUJWa1gmb2vp8=";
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
