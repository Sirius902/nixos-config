{pkgs, ...}: {
  imports = [
    ./options.nix
    ./dusklight.nix
    ./zelda64recomp.nix
  ];

  my.games.packages = [
    pkgs.archipelago
  ];
}
