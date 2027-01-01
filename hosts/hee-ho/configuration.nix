{config, ...}: {
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ../../modules/nixos/pc.nix
    ../../modules/nixos/profiles/standard.nix
    ../../modules/nixos/microvms
    ../../modules/nixos/services/savesync-server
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

  my.watchdog = {
    enable = true;
    softdog = true;
  };
  # ASUS Z390 BIOS halts iTCO_wdt (timeleft stays at timeout), and intel_oc_wdt
  # can halt POST in Safe Mode / F1; blacklist both so softdog claims watchdog0.
  # TODO(Sirius902) Drop if a BIOS update unlocks iTCO_wdt countdown.
  boot.blacklistedKernelModules = ["iTCO_wdt" "intel_oc_wdt"];

  my.microvms = {
    owner = "chris";
    adminKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFm07l4E9MFmWAT3uL4iVuwjVjerF1fSv3GTQwZJKECD chris@hee-ho"
    ];
  };

  my.savesyncServer = {
    enable = true;
    dataDir = "/media/data/srv/savesync";
    requireMountPoint = "/media/data/srv/savesync";
    hotplugMount = false;
    port = 8420;
    allowedHostLabels = ["hee-ho"];
    auth.tailscale = {
      enable = true;
      allowedUsers = ["Sirius902@github"];
      allowedNodes = [
        "sirius-lee"
        "nixtower"
        "nixybingus"
        "steamdeck"
        "tralsebook-v2"
      ];
    };
  };

  services.sanoid = {
    enable = true;
    templates.savesync = {
      frequently = 0;
      hourly = 0;
      daily = 14;
      weekly = 8;
      monthly = 6;
      yearly = 0;
      autosnap = true;
      autoprune = true;
    };
    datasets."data/srv/savesync" = {
      useTemplate = ["savesync"];
    };
  };

  my.zfs.arcMaxGiB = 6;
  # cloud-hypervisor backs guest RAM with Shmem (anonymous LRU); avoid swapping live VMs into zram.
  boot.kernel.sysctl."vm.swappiness" = 60;

  systemd.slices.nix.sliceConfig = {
    MemoryHigh = "3G";
    MemoryMax = "4G";
    MemorySwapMax = "2G";
  };

  nix.settings = {
    max-jobs = 1;
    cores = 2;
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

  environment.systemPackages = [
    config.my.jdk
  ];

  home-manager.users.chris.imports = [../../homes/chris];

  system.stateVersion = "26.11";
}
