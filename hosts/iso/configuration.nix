{
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    (modulesPath + "/installer/cd-dvd/installation-cd-graphical-gnome.nix")
    (modulesPath + "/installer/cd-dvd/channel.nix")
    ../../modules/nixos/profiles/installer.nix
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";

  programs.git.enable = true;

  environment.systemPackages = [
    pkgs.ghostty
    pkgs.pv
  ];
}
