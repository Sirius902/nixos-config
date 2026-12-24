{lib, ...}: {
  boot.initrd.kernelModules = ["dm-crypt" "btrfs" "ext4" "vfat"];
  networking.useDHCP = lib.mkDefault true;
  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
}
