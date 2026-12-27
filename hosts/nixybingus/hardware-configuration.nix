{lib, ...}: {
  boot.initrd.kernelModules = ["dm-crypt" "btrfs"];
  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";
}
