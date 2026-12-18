{pkgs, ...}: {
  imports = [
    ../../modules/home/helix.nix
    ../../modules/home/zellij
    ./git.nix
    ./shell.nix
  ];

  home.stateVersion = "26.11";

  programs.direnv.enable = true;

  programs.helix.extraPackages = [
    pkgs.nixd
    pkgs.rust-analyzer
    pkgs.taplo
    pkgs.luaPackages.teal-language-server
    pkgs.zls
  ];

  home.packages = [
    pkgs.antigravity-cli
    pkgs.claude-code
    pkgs.codex
    pkgs.fzf
    pkgs.jq
    pkgs.just
    pkgs.pure-prompt
    pkgs.ripgrep
  ];
}
