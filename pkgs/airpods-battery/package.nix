{
  lib,
  stdenv,
  rustPlatform,
  cargo,
  rustc,
  clippy,
  rustfmt,
}:
rustPlatform.buildRustPackage (finalAttrs: {
  pname = "airpods-battery";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./src
    ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  __structuredAttrs = true;

  passthru.tests = {
    fmt = stdenv.mkDerivation {
      name = "airpods-battery-fmt";
      inherit (finalAttrs) src;
      nativeBuildInputs = [
        cargo
        rustfmt
      ];
      dontBuild = true;
      doCheck = true;
      checkPhase = ''
        runHook preCheck
        cargo fmt --all -- --check
        runHook postCheck
      '';
      installPhase = ''
        touch "$out"
      '';
    };

    clippy = stdenv.mkDerivation {
      name = "airpods-battery-clippy";
      inherit (finalAttrs) src cargoDeps;
      nativeBuildInputs = [
        rustPlatform.cargoSetupHook
        cargo
        rustc
        clippy
      ];
      dontBuild = true;
      doCheck = true;
      checkPhase = ''
        runHook preCheck
        cargo clippy --offline -j "$NIX_BUILD_CORES" --all-targets -- -D warnings
        runHook postCheck
      '';
      installPhase = ''
        touch "$out"
      '';
    };
  };

  meta = {
    description = "BlueZ BatteryProvider1 daemon for Apple AirPods";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.linux;
    mainProgram = "airpods-battery";
  };
})
