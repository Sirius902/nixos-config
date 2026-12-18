{
  config,
  pkgs,
  ...
}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/standard.nix
    ../../modules/services/games/svends/default.nix
    ../../modules/services/games/synergyds/default.nix
    ../../modules/microvm-host.nix
    ./anchor-vm.nix
    ./atm10-vm.nix
    ./eno2-e1000e-hang-workaround.nix
  ];

  networking.hostId = "b0e08309";

  my.microvmHost = {
    enable = true;
    externalInterface = "eno2";
    identityFile = "/home/chris/.ssh/id_ed25519";
  };

  my.memory = {
    enable = true;
    ramGiB = 32;
  };

  services.svends = {
    enable = true;
    autoStart = false;
    openFirewall = true;
    insecure = true;
  };

  sops.secrets.srcdsExtraCommandLine = {};
  services.synergyds = {
    enable = true;
    autoStart = false;
    openFirewall = true;
    insecure = true;
    extraCommandLineFile = config.sops.secrets.srcdsExtraCommandLine.path;
  };

  # 32069 is hkmp; atm10's 25565 and anchor's 43383 are DNAT'd to their microVMs
  # (<vm>-hostnet), not opened here.
  networking.firewall.allowedTCPPorts = [25566 32069];
  networking.firewall.allowedUDPPorts = [25566 32069];

  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
    extraSetFlags = ["--advertise-exit-node" "--advertise-routes=192.168.1.0/24"];
  };

  # Keep the OOM-killer off the remote-access path under memory pressure (sshd is
  # already -1000; the atm10 microVM is set to be sacrificed first).
  systemd.services.tailscaled.serviceConfig.OOMScoreAdjust = -900;

  environment.systemPackages = [
    config.my.jdk
  ];

  programs.zsh.enable = true;

  users.users.chris = {
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups = ["networkmanager" "wheel" "svends" "synergyds"];
    openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;
  };

  home-manager.users.chris.imports = [../../homes/chris];

  system.stateVersion = "26.11";
}
