{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  sshKeys = import ../../../homes/chris/ssh-authorized-keys.nix;
in {
  imports = [
    ../kernel.nix
    ../openssh.nix
    ../zfs.nix
  ];

  environment.systemPackages = [
    pkgs.croc
    pkgs.disko
    pkgs.ghostty.terminfo
    pkgs.glow
    pkgs.helix
    pkgs.htop
    pkgs.just
    pkgs.nvme-cli
    pkgs.smartmontools
  ];

  services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";

  users.users.root.openssh.authorizedKeys.keys = sshKeys;

  users.users.nixos = {
    openssh.authorizedKeys.keys = sshKeys;
  };

  # TODO(Sirius902) Drop once nixpkgs stops callPackage-injecting pkgs.symlinks
  # into makeInitrdNG's `symlinks ? {}` parameter when netboot.nix omits it.
  system.build = lib.mkIf (options ? netboot) {
    netbootRamdisk = lib.mkForce (pkgs.makeInitrdNG {
      inherit (config.boot.initrd) compressor compressorArgs;
      prepend = ["${config.system.build.initialRamdisk}/initrd"];
      symlinks = {};
      contents = [
        {
          source = config.system.build.squashfsStore;
          target = "/nix-store.squashfs";
        }
      ];
    });
  };

  system.stateVersion = lib.mkDefault lib.trivial.release;
}
