{
  lib,
  nix-update-script,
  stdenv,
}: finalAttrs: prevAttrs: {
  pname = "shipwright-stable";
  version = "9.3.3";

  src = prevAttrs.src.override {
    rev = null;
    tag = finalAttrs.version;
    hash = "sha256-FN8wk4cnP2HGx0w0W3Oga8r8KXpmVXpechWY30HBpfY=";
    postCheckout = ''
      git -C "$out" rev-parse --short=7 HEAD > "$out/GIT_COMMIT_HASH"
    '';
  };

  postPatch =
    prevAttrs.postPatch
    + ''
      substituteInPlace soh/soh/OTRGlobals.h \
        --replace-fail 'const std::string appShortName = "soh";' 'const std::string appShortName = "soh-stable";'
    '';

  postInstall =
    prevAttrs.postInstall
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      substituteInPlace $out/Applications/soh-stable.app/Contents/Info.plist \
        --replace-fail \
          "<string>Ship of Harkinian</string>" \
          "<string>Ship of Harkinian (Stable)</string>" \
        --replace-fail \
          "<string>com.shipofharkinian.ShipOfHarkinian</string>" \
          "<string>com.shipofharkinian.ShipOfHarkinian.Stable</string>" \
        --replace-fail \
          "<string>~/Library/Application Support/com.shipofharkinian.soh</string>" \
          "<string>~/Library/Application Support/com.shipofharkinian.soh-stable</string>"
    '';

  passthru =
    prevAttrs.passthru
    // {
      updateScript = nix-update-script {
        extraArgs = [
          "--version-regex=([0-9].*)"
        ];
      };
    };

  meta =
    prevAttrs.meta
    // {
      changelog = "https://github.com/HarbourMasters/Shipwright/releases/tag/${finalAttrs.version}";
    };
}
