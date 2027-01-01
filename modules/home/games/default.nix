{pkgs, ...}: {
  imports = [
    ./options.nix
    ./_2ship2harkinian.nix
    ./dusklight.nix
    ./shipwright.nix
    ./zelda64recomp.nix
  ];

  my.games.packages = [
    pkgs.archipelago
    pkgs.loot
    pkgs.poptracker
    pkgs.rpcs3
    pkgs.wrye-bash
    pkgs.xash3d-fwgs
  ];
}
