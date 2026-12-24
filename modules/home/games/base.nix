{
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./_2ship2harkinian.nix
    ./dusklight.nix
    ./shipwright.nix
    ./zelda64recomp.nix
  ];

  home.packages =
    [
      pkgs.poptracker
      pkgs.rpcs3
      pkgs.xash3d-fwgs
    ]
    ++ lib.optional pkgs.stdenv.hostPlatform.isx86_64 pkgs.archipelago;
}
