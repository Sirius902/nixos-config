{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ./pipewire-crackle-fix.nix
    ../../modules/nixos/profiles/desktop-pc.nix
  ];

  networking.hostId = "49e32584";

  my.zfs.arcMaxGiB = 16;

  nix.settings = {
    max-jobs = 2;
    cores = 8;
  };

  # Keep Nix builds on CCD1 (frequency die) so they cannot evict CCD0's 3D V-Cache.
  systemd.slices.nix.sliceConfig.AllowedCPUs = "8-15,24-31";

  boot.kernelModules = ["nct6683"];
  boot.extraModprobeConfig = "options amd_3d_vcache x3d_mode=cache";

  services.tailscale = {
    useRoutingFeatures = "both";
    extraSetFlags = ["--advertise-exit-node" "--advertise-routes=10.0.0.0/24"];
  };

  my.vfio = {
    enable = true;
    cpu = "amd";
    gpu = "amdgpu";
  };

  home-manager.users.chris = {
    imports = [
      ../../homes/chris/workstation.nix
      ../../modules/home/games/x86.nix
    ];

    home.sessionVariables.SOPS_AGE_KEY_CMD = "doas /run/current-system/sw/bin/systemd-creds decrypt --name=sops-admin-key /persist/config/sops/admin.cred -";

    chris.desktop.niriOutputs = ''
      output "DP-1" {
          mode "2560x1440@165.080"
          variable-refresh-rate on-demand=true
      }

      output "DP-2" {
          mode "2560x1440@165.080"
          variable-refresh-rate on-demand=true
      }
    '';

    chris.games.fpsLimit = 157;
  };

  system.stateVersion = "26.11";
}
