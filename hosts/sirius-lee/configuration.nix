{pkgs, ...}: {
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ./pipewire-crackle-fix.nix
    ../../modules/nixos/profiles/workstation.nix
  ];

  networking.hostId = "49e32584";

  my.memory = {
    enable = true;
    ramGiB = 64;
  };

  boot.kernelModules = ["nct6683"];
  boot.binfmt.emulatedSystems = ["aarch64-linux"];

  services.tailscale = {
    useRoutingFeatures = "both";
    extraSetFlags = ["--advertise-exit-node" "--advertise-routes=10.0.0.0/24"];
  };

  my.vfio = {
    enable = true;
    cpu = "amd";
    gpu = "amdgpu";
  };

  my.librepods.enable = true;
  services.displayManager.noctalia-greeter.passwordlessSyncUsers = ["chris"];

  programs.zsh.enable = true;

  users.users.chris = {
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups = [
      "networkmanager"
      "wheel"
      "libvirtd"
      "zfs-admin"
      "nice"
      "librepods"
    ];
    openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;
  };

  home-manager.users.chris = {
    imports = [../../homes/chris/workstation.nix];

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
