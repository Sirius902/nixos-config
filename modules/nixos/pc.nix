{lib, ...}: {
  imports = [
    ./secure-boot.nix
    ./gpu.nix
    ./vfio.nix
  ];

  boot.loader.systemd-boot.enable = lib.mkDefault true;
  boot.loader.systemd-boot.configurationLimit = lib.mkDefault 25;
  boot.loader.efi.canTouchEfiVariables = lib.mkDefault true;

  services.fwupd.enable = lib.mkDefault true;
  services.smartd.enable = lib.mkDefault true;
}
