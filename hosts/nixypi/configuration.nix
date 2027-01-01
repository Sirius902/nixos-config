{
  inputs,
  pkgs,
  ...
}: {
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/base.nix
    ../../modules/nixos/raspberry-pi.nix
    ../../modules/nixos/services/savesync-server
  ];

  my.raspberryPi.model = "pi4";

  boot.loader.generic-extlinux-compatible.configurationLimit = 10;

  networking.hostId = "cec2b15d";
  networking.modemmanager.enable = false;

  my.watchdog.enable = true;

  # Keep the 200+ MiB nixpkgs source tree out of the Pi's runtime closure while
  # keeping `nix run nixpkgs#...` pinned to the exact commit the host runs.
  nixpkgs.flake = {
    setFlakeRegistry = false;
    setNixPath = false;
  };
  nix.registry.nixpkgs.to = {
    type = "github";
    owner = "Sirius902";
    repo = "nixpkgs";
    inherit (inputs.nixpkgs) rev;
  };

  services.tailscale.enable = true;

  services.journald.settings.Journal = {
    SystemMaxUse = "100M";
    SyncIntervalSec = "10m";
  };

  nix.settings = {
    max-jobs = 1;
    cores = 2;
  };

  environment.systemPackages = [
    pkgs.wakeonlan
  ];

  home-manager.users.chris.imports = [../../homes/chris/dev.nix];

  system.stateVersion = "26.11";
}
