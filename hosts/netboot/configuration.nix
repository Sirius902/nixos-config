{
  config,
  lib,
  modulesPath,
  pkgs,
  ...
}: let
  rev =
    if config.system.configurationRevision != null
    then config.system.configurationRevision
    else "dirty";

  revision = pkgs.writeText "netboot-revision" ''
    label=${config.system.nixos.label}
    rev=${rev}
    toplevel=${config.system.build.toplevel}
  '';
in {
  imports = [
    (modulesPath + "/installer/netboot/netboot-minimal.nix")
    ../../modules/nixos/profiles/installer.nix
  ];

  system.build.netbootTree = pkgs.linkFarm "netboot-tree" [
    {
      name = "bzImage";
      path = "${config.system.build.kernel}/${config.system.boot.loader.kernelFile}";
    }
    {
      name = "initrd";
      path = "${config.system.build.netbootRamdisk}/initrd";
    }
    {
      name = "netboot.ipxe";
      path = "${config.system.build.netbootIpxeScript}/netboot.ipxe";
    }
    {
      name = "revision";
      path = revision;
    }
  ];

  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
