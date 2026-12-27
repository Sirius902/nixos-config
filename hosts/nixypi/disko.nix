{
  imports = [
    ../../modules/nixos/disko/raspberry-pi.nix
  ];

  my.disko.raspberryPi = {
    enable = true;
    device = "/dev/disk/by-id/mmc-ED2S5_0x950a558a";
  };
}
