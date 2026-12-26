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

  systemd.tmpfiles.rules = [
    "d /mnt 0755 root root -"
  ];

  services.fwupd.enable = lib.mkDefault true;
  services.smartd.enable = lib.mkDefault true;

  programs.nix-ld.enable = true;

  environment.systemPackages = [
    pkgs._7zz-rar
    pkgs.drill
    pkgs.lm_sensors
    pkgs.nvme-cli
    pkgs.pciutils
    pkgs.pv
    pkgs.smartmontools
    pkgs.unzip
    pkgs.wget
    pkgs.zip
  ];
}
