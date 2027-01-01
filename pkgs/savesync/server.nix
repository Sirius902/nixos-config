{
  lib,
  rustPlatform,
  pkg-config,
  sqlite,
}:
rustPlatform.buildRustPackage {
  pname = "savesync-server";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./Cargo.toml
      ./Cargo.lock
      ./crates
    ];
  };

  cargoLock.lockFile = ./Cargo.lock;
  cargoBuildFlags = ["-p" "savesync-server"];
  cargoTestFlags = ["-p" "savesync-core" "-p" "savesync-server"];

  nativeBuildInputs = [pkg-config];
  buildInputs = [sqlite];

  __structuredAttrs = true;

  meta = {
    description = "Content-addressed game save synchronization server";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
    mainProgram = "savesync-server";
  };
}
