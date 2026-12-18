{
  config,
  pkgs,
  ...
}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/standard.nix
    ../../modules/nixos/microvms
    ./vms/anchor.nix
    ./vms/atm10.nix
    ./vms/rl2.nix
    ./vms/svends.nix
    ./vms/synergyds.nix
    ./vms/tes3mp.nix
    ./eno2-e1000e-hang-workaround.nix
  ];

  networking.hostId = "b0e08309";
  networking.networkmanager.unmanaged = ["interface-name:enp6s0"];

  my.microvms = {
    owner = "chris";
    adminKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFm07l4E9MFmWAT3uL4iVuwjVjerF1fSv3GTQwZJKECD chris@hee-ho"
    ];
  };

  my.memory = {
    enable = true;
    ramGiB = 32;
    arcMaxGiB = 6;
  };

  # Native test servers, reachable only over Tailscale; 32069 is hkmp. The
  # microVMs open their own ports (vms/).
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [25566 32069];
  networking.firewall.interfaces.tailscale0.allowedUDPPorts = [25566 32069];

  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
    extraSetFlags = ["--advertise-exit-node" "--advertise-routes=192.168.1.0/24"];
  };

  # Keep the OOM-killer off the remote-access path under memory pressure (sshd is
  # already -1000; the microVMs carry positive OOM scores so they are sacrificed first).
  systemd.services.tailscaled.serviceConfig.OOMScoreAdjust = -900;

  environment.systemPackages = [
    config.my.jdk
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
