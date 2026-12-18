{pkgs, ...}: {
  imports = [
    ./_2ship2harkinian.nix
    ./dusklight.nix
    ./shipwright.nix
    ./zelda64recomp.nix
  ];

  home.packages = [
    pkgs.archipelago
    pkgs.poptracker
    pkgs.rpcs3
    pkgs.xash3d-fwgs
  ];
}
