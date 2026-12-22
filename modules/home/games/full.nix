{pkgs, ...}: {
  imports = [./base.nix];

  home.packages = [
    pkgs.loot
    pkgs.wrye-bash
  ];
}
