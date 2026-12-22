{
  lib,
  pkgs,
  ...
}: {
  imports = [
    ../kernel.nix
    ../openssh.nix
    ../zfs.nix
  ];

  environment.systemPackages = [
    pkgs.croc
    pkgs.disko
    pkgs.ghostty.terminfo
    pkgs.helix
    pkgs.htop
    pkgs.just
  ];

  users.users.nixos = {
    openssh.authorizedKeys.keys = import ../../../homes/chris/ssh-authorized-keys.nix;
  };

  system.stateVersion = lib.mkDefault lib.trivial.release;
}
