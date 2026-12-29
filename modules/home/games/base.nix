{
  lib,
  pkgs,
  ...
}: let
  inherit (pkgs.stdenv) hostPlatform;
  x86OnlyPackages = [
    pkgs.archipelago
    pkgs.dusklight
    pkgs.zelda64recomp
  ];
in {
  imports = [
    ./options.nix
    ./_2ship2harkinian.nix
    ./shipwright.nix
  ];

  my.games.packages = [
    pkgs.loot
    pkgs.poptracker
    pkgs.rpcs3
    pkgs.wrye-bash
    pkgs.xash3d-fwgs
  ];

  assertions = lib.optionals (hostPlatform.isLinux && !hostPlatform.isx86_64) (
    map (pkg: {
      assertion = !(lib.meta.availableOn hostPlatform pkg);
      message = "${pkg.pname or pkg.name} is now available on ${hostPlatform.system}; move it out of modules/home/games/x86.nix into base.nix.";
    })
    x86OnlyPackages
  );
}
