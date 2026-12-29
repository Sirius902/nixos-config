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
    pkgs.taplo
  ];

  home.packages = [
    pkgs.croc
    pkgs.fzf
    pkgs.glow
    pkgs.jq
    pkgs.just
    pkgs.pure-prompt
    pkgs.ripgrep
  ];
}
