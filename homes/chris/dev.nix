{pkgs, ...}: {
  imports = [
    ./base.nix
  ];

  programs.helix.extraPackages = [
    pkgs.rust-analyzer
    pkgs.luaPackages.teal-language-server
    pkgs.zls
  ];

  home.packages = [
    pkgs.age
    pkgs.antigravity-cli
    pkgs.claude-code
    pkgs.codex
    pkgs.sops
  ];
}
