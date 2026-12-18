{pkgs, ...}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/base.nix
    ../../modules/nixos/raspberry-pi.nix
  ];

  my.raspberryPi.model = "pi3";

  networking.hostId = "4786fd98";

  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
  };

  services.journald.settings.Journal.SystemMaxUse = "100M";

  my.memory = {
    enable = true;
    ramGiB = 1;
    zramAlgorithm = "lz4"; # cheap on the Pi 3's weak cores; ratio matters less than latency here
  };

  environment.systemPackages = [
    pkgs.wakeonlan
  ];

  programs.zsh.enable = true;

  users.users.chris = {
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups = ["networkmanager" "wheel"];
    openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;
  };

  home-manager.users.chris.imports = [../../homes/chris];

  system.stateVersion = "26.11";
}
