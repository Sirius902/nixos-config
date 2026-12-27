{
  lib,
  options,
  pkgs,
  ...
}: {
  # The Nommo's linear-volume quirk needs 7.1+; 7.3 is the announced next LTS,
  # which ZFS keeps supporting.
  boot.kernelPackages = lib.mkDefault pkgs.linuxKernel.packages.linux_7_3;

  assertions = lib.mkIf (options.boot.kernelPackages.highestPrio == (lib.mkDefault null).priority) [
    {
      assertion = lib.versionOlder pkgs.linuxPackages.kernel.version "7.3";
      message = "nixpkgs' default kernel is now ${pkgs.linuxPackages.kernel.version}; drop the Linux 7.3 pin in modules/nixos/kernel.nix.";
    }
  ];
}
