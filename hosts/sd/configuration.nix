{
  lib,
  modulesPath,
  pkgs,
  ...
}: {
  imports = [
    (modulesPath + "/installer/sd-card/sd-image-aarch64-installer.nix")
    ../../modules/nixos/profiles/installer.nix
  ];

  nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";

  environment.systemPackages = [
    pkgs.nvd
    pkgs.wakeonlan
  ];

  sdImage.compressImage = false;
}
