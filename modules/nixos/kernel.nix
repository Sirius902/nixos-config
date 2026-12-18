{
  lib,
  pkgs,
  ...
}: {
  # The Nommo's linear-volume quirk needs 7.1+; 7.3 is the announced next LTS,
  # which ZFS keeps supporting.
  boot.kernelPackages = pkgs.linuxKernel.packages.linux_7_3;

  assertions = [
    {
      assertion = lib.versionOlder pkgs.linuxPackages.kernel.version "7.3";
      message = "nixpkgs' default kernel is now ${pkgs.linuxPackages.kernel.version}; drop the Linux 7.3 pin in modules/nixos/kernel.nix.";
    }
  ];
}
