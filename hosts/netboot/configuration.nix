{
  lib,
  modulesPath,
  ...
}: {
  imports = [
    (modulesPath + "/installer/netboot/netboot-minimal.nix")
    ../../modules/nixos/profiles/installer.nix
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
