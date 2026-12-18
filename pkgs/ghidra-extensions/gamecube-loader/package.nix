{
  lib,
  ghidra,
  gradle,
  fetchFromGitHub,
  ant,
  nix-update-script,
}:
ghidra.buildGhidraExtension (finalAttrs: {
  pname = "GameCubeLoader";
  version = "1.3.2-unstable-2026-12-17";

  src = fetchFromGitHub {
    owner = "Cuyler36";
    repo = "Ghidra-GameCube-Loader";
    rev = "78f0a72852330010060bd92c30cc4d30f5a3d0fb";
    hash = "sha256-x1a+1RJwbwjfis7SGgOsuYpdgAJ6ZFEvR5FAzodWXWQ=";
  };

  nativeBuildInputs = [ant];

  strictDeps = true;
  __structuredAttrs = true;

  postPatch = ''
    substituteInPlace build.gradle \
      --replace-fail '-''${getGitHash()}' '-${finalAttrs.version}'

    # FUTURE(Sirius902) git patch for these?
    substituteInPlace data/buildLanguage.xml \
      --replace-fail \
        '<import file="../.antProperties.xml" optional="false" />' \
        '<import file="../.antProperties.xml" optional="true" />' \
      --replace-fail \
        '<arg value="-i"/>' \
        "" \
      --replace-fail \
        '<arg value="sleighArgs.txt"/>' \
        ""

    substituteInPlace src/main/java/gamecubeloader/rso/RSOHeader.java \
      --replace-fail \
      'public boolean IsValid(BinaryReader reader)' \
      'public boolean IsValid(BinaryReader reader) throws IOException'
  '';

  configurePhase = ''
    runHook preConfigure

    # this doesn't really compile, it compresses sinc into sla
    pushd data
    ant -f buildLanguage.xml -Dghidra.install.dir=${ghidra}/lib/ghidra sleighCompile
    popd

    runHook postConfigure
  '';

  mitmCache = gradle.fetchDeps {
    pkg = finalAttrs.finalPackage;
    data = ./deps.json;
  };

  passthru.updateScript = nix-update-script {extraArgs = ["--version=branch"];};

  meta = {
    description = "Nintendo GameCube Binary Loader for Ghidra";
    homepage = "https://github.com/Cuyler36/Ghidra-GameCube-Loader";
    sourceProvenance = with lib.sourceTypes; [
      fromSource
      binaryBytecode
    ];
    license = lib.licenses.asl20;
    maintainers = with lib.maintainers; [sirius902];
    inherit (ghidra.meta) platforms;
  };
})
