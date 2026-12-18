{
  hlsdk-portable,
  nix-update-script,
}:
hlsdk-portable.overrideAttrs (prevAttrs: {
  pname = prevAttrs.pname + "-opfor";
  version = "0-unstable-2026-12-12";

  src = prevAttrs.src.override {
    rev = "57f61df1f7a39abaecad341118cc07b17379d421";
    hash = "sha256-9cxFkerW4Ucpr/DFbY8ca9xf4UYWnfnieV9HihF75p8=";
  };

  passthru =
    (prevAttrs.passthru or {})
    // {
      modDir = "gearbox";

      updateScript = nix-update-script {
        extraArgs = [
          "--version=branch=opfor"
          "--version-regex=(0-unstable-.*)"
        ];
      };
    };

  meta =
    (prevAttrs.meta or {})
    // {
      description = "Half-Life: Opposing Force game libraries for Xash3D FWGS";
    };
})
