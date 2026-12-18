{
  lib,
  buildGoModule,
  fetchFromGitHub,
  lua5_1,
  lua5_4,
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

  subPackages = ["cmd/sni"];

  ldflags = [
    "-s"
    "-w"
    "-X main.version=v${finalAttrs.version}"
    "-X main.date=1970-01-01T00:00:00Z"
    "-X main.builtBy=nix"
  ];

  postInstall =
    ''
      install -Dm644 cmd/sni/apps.yaml $out/share/${finalAttrs.pname}/apps.yaml
      install -Dm644 -t $out/share/${finalAttrs.pname}/lua lua/*.lua
      install -Dm644 -t $out/share/licenses/${finalAttrs.pname} LICENSE
    ''
    + lib.optionalString stdenv.hostPlatform.isLinux ''
      # Copied: nixpkgs' Lua packages keep luarocks and its tools in their runtime closure.
      install -Dm755 ${lua5_1.pkgs.luasocket}/lib/lua/5.1/socket/core.so \
        $out/lib/${finalAttrs.pname}/socket-linux-5-1.so
      install -Dm755 ${lua5_4.pkgs.luasocket}/lib/lua/5.4/socket/core.so \
        $out/lib/${finalAttrs.pname}/socket-linux-5-4.so
      mkdir -p $out/share/${finalAttrs.pname}/lua/x64
      ln -s ../../../../lib/${finalAttrs.pname}/socket-linux-5-1.so \
        $out/share/${finalAttrs.pname}/lua/x64/socket-linux-5-1.so
      ln -s ../../../../lib/${finalAttrs.pname}/socket-linux-5-4.so \
        $out/share/${finalAttrs.pname}/lua/x64/socket-linux-5-4.so
      install -Dm644 lua/x64/luasocket.LICENSE.txt \
        $out/share/licenses/${finalAttrs.pname}/luasocket.LICENSE.txt
    '';

  passthru.updateScript = nix-update-script {};

  meta = {
    description = "Interface for retro game consoles to communicate with the outside world";
    homepage = "https://github.com/alttpo/sni";
    changelog = "https://github.com/alttpo/sni/releases/tag/${finalAttrs.src.tag}";
    license = with lib.licenses; [
      mit
      # lua/Connector.lua
      gpl3Plus
      wtfpl
    ];
    mainProgram = "sni";
    maintainers = with lib.maintainers; [sirius902];
    platforms = lib.platforms.linux ++ lib.platforms.darwin;
  };
})
