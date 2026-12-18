{pkgs, ...}: {
  imports = [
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

  my.rnnoise.micNodeName = "alsa_input.usb-HP__Inc_HyperX_SoloCast-00.iec958-stereo";

  environment.systemPackages = [pkgs.flatpak];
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
    ];
    openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;
  };

  home-manager.users.chris = {
    imports = [../../homes/chris/workstation.nix];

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

    home.packages = [pkgs.librepods];
  };

  system.stateVersion = "26.11";
}
