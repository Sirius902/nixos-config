{
  inputs,
  lib,
  pkgs,
  ...
}: {
  imports = [
    inputs.home-manager.darwinModules.default
  ];

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    extraSpecialArgs = {inherit inputs;};
  };

  programs.nh.enable = true;
  environment.systemPackages = [pkgs.just];

  # Keep ProcessType at Standard (Adaptive only promotes over XPC, not
  # nix-daemon's Unix socket) and yield to foreground apps via Nice/LowPriorityIO.
  nix = {
    daemonIOLowPriority = true;
    settings = {
      max-jobs = lib.mkDefault 2;
      cores = lib.mkDefault 4;
    };
  };

  launchd.daemons.nix-daemon.serviceConfig.Nice = 15;

  fonts.packages = [pkgs.nerd-fonts.jetbrains-mono];

  nixpkgs.hostPlatform = "aarch64-darwin";

  security.pam.services.sudo_local.touchIdAuth = true;
}
