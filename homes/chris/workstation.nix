{lib, ...}: {
  imports = [
    ./default.nix
    ./games.nix
  ];

  chris.desktop.enable = lib.mkDefault true;
}
