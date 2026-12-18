{
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./dev.nix
    ./desktop.nix
  ];

  chris.git.signCommits = lib.mkDefault pkgs.stdenv.hostPlatform.isLinux;
}
