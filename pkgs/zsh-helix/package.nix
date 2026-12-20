{
  lib,
  pure-prompt,
  runCommand,
  stdenvNoCC,
  zsh,
  zsh-autosuggestions,
  zsh-syntax-highlighting,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "zsh-helix";
  version = "0.1.0";

  src = ./src;

  installPhase = ''
    runHook preInstall

    install -Dm444 zsh-helix.plugin.zsh -t "$out/share/${finalAttrs.pname}"
    install -Dm444 lib/*.zsh -t "$out/share/${finalAttrs.pname}/lib"

    runHook postInstall
  '';

  dontBuild = true;
  dontConfigure = true;
  strictDeps = true;
  __structuredAttrs = true;

  passthru.tests = {
    unit =
      runCommand "zsh-helix-unit" {
        nativeBuildInputs = [zsh];
      } ''
        zsh -f ${./tests/run-unit.zsh} ${finalAttrs.finalPackage}/share/${finalAttrs.pname}
        touch "$out"
      '';

    pty =
      runCommand "zsh-helix-pty" {
        nativeBuildInputs = [zsh];
      } ''
        zsh -f ${./tests/run-pty.zsh} \
          ${finalAttrs.finalPackage}/share/${finalAttrs.pname} \
          ${pure-prompt}/share/zsh/site-functions \
          ${zsh-syntax-highlighting}/share/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh \
          ${zsh-autosuggestions}/share/zsh-autosuggestions/zsh-autosuggestions.zsh
        touch "$out"
      '';
  };

  meta = {
    description = "Helix selection-first modal editing with multi-cursor support for Zsh ZLE";
    license = lib.licenses.mit;
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.unix;
  };
})
