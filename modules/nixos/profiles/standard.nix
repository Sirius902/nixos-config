{
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./base.nix
    ../jdk.nix
    ../secure-boot.nix
  ];

  boot.loader.systemd-boot.enable = lib.mkDefault true;
  boot.loader.systemd-boot.configurationLimit = lib.mkDefault 25;
  boot.loader.efi.canTouchEfiVariables = true;

  services.fwupd.enable = lib.mkDefault true;
  services.smartd.enable = lib.mkDefault true;

  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
  ];

  programs.nix-ld.enable = true;

  environment.systemPackages = [
    pkgs._7zz-rar
    pkgs.drill
    pkgs.lm_sensors
    pkgs.pciutils
    pkgs.pv
    pkgs.smartmontools
    pkgs.unzip
    pkgs.wget
    pkgs.zip
  ];
}
