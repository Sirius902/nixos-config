{lib, ...}: {
  imports = [
    ../pc.nix
    ./workstation.nix
  ];

  my.gpu = lib.mkDefault "amd";
  my.secureBoot.enable = lib.mkDefault true;
  my.virtualization.enable = lib.mkDefault true;

  programs.coolercontrol.enable = lib.mkDefault true;
  boot.binfmt.emulatedSystems = lib.mkDefault ["aarch64-linux"];
}
