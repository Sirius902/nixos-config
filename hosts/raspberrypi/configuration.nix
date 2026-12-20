{
  inputs,
  pkgs,
  ...
}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/base.nix
    ../../modules/nixos/raspberry-pi.nix
    ../../modules/nixos/services/netboot-server
  ];

  my.raspberryPi.model = "pi3";

  my.netbootServer = {
    enable = true;
    interface = "enu1u4";
    subnet = "192.168.1.0";
    clientMacs = [
      "04:d9:f5:1e:d3:71" # hee-ho eno2 (I219-V)
      "00:e0:4c:68:4d:0f" # hee-ho enp6s0
      "00:e0:4c:68:4d:10" # hee-ho enp7s0
    ];
  };

  # FAT32 has no journal and Linux never needs /boot/firmware after U-Boot
  # hands off; don't drop a headless Pi into emergency mode on a dirty bit.
  fileSystems."/boot/firmware".options = ["nofail"];

  networking.hostId = "4786fd98";
  networking.modemmanager.enable = false;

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

  home-manager.users.chris.imports = [../../homes/chris/base.nix];

  system.stateVersion = "26.11";
}
