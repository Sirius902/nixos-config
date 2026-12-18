{
  lib,
  buildGoModule,
  fetchFromGitHub,
  pkg-config,
  gtk3,
  libayatana-appindicator,
  nix-update-script,
  stdenv,
}:
buildGoModule (finalAttrs: {
  pname = "sni";
  version = "0.0.104a";

  src = fetchFromGitHub {
    owner = "alttpo";
    repo = "sni";
    tag = "v${finalAttrs.version}";
    hash = "sha256-C2UZE/REe/FqkRNK9To7Qc5pQa/OI55TRb2kpSSQ0Ak=";
  };

  vendorHash = "sha256-o4CShxZ8HUL2zcIEcdhr7xTjuVUIPj86zyRTYgsC6dc=";

  __structuredAttrs = true;

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [pkg-config];

  buildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    gtk3
    libayatana-appindicator
  ];

  subPackages = ["cmd/sni"];

  ldflags = [
    "-s"
    "-w"
    "-X main.version=v${finalAttrs.version}"
    "-X main.commit=${finalAttrs.src.tag}"
    "-X main.builtBy=nix"
  ];

  postInstall = ''
    install -Dm644 cmd/sni/apps.yaml $out/share/sni/apps.yaml
    cp -r lua $out/share/sni/lua
  '';

  passthru.updateScript = nix-update-script {};

  meta = {
    description = "Interface for retro game consoles to communicate with the outside world";
    homepage = "https://github.com/alttpo/sni";
    changelog = "https://github.com/alttpo/sni/releases/tag/${finalAttrs.src.tag}";
    license = lib.licenses.mit;
    mainProgram = "sni";
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
})
