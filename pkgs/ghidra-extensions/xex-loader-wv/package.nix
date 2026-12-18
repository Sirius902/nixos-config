{
  lib,
  ghidra,
  gradle,
  fetchFromGitHub,
  ant,
  nix-update-script,
}:
ghidra.buildGhidraExtension (finalAttrs: {
  pname = "XEXLoaderWV";
  version = "12.2-unstable-2026-11-17";

  src = fetchFromGitHub {
    owner = "zeroKilo";
    repo = "XEXLoaderWV";
    rev = "a8a1d0d3923d25163c5a401f8198236075129571";
    hash = "sha256-ixYHTw+ELL4KgJ6L2M2X/H5v5NARvGTU6pYY0n+QKGA=";
  };

  sourceRoot = "${finalAttrs.src.name}/XEXLoaderWV";

  nativeBuildInputs = [ant];

  strictDeps = true;
  __structuredAttrs = true;

  configurePhase = ''
    runHook preConfigure

    # this doesn't really compile, it compresses sinc into sla
    pushd data
    ant -f build.xml -Dghidra.install.dir=${ghidra}/lib/ghidra sleighCompile
    popd

    runHook postConfigure
  '';

  mitmCache = gradle.fetchDeps {
    pkg = finalAttrs.finalPackage;
    data = ./deps.json;
  };

  passthru.updateScript = nix-update-script {extraArgs = ["--version=branch"];};

  meta = {
    description = "Ghidra Loader Module for X360 XEX Files";
    homepage = "https://github.com/zeroKilo/XEXLoaderWV";
    sourceProvenance = with lib.sourceTypes; [
      fromSource
      binaryBytecode
    ];
    license = lib.licenses.unfree;
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.unix;
  };
})
