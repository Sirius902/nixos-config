{pkgs, ...}: {
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/workstation.nix
  ];

  networking.hostId = "1a14084a";

  my.memory = {
    enable = true;
    ramGiB = 32;
  };

  boot.loader.limine.maxGenerations = 25;
  boot.kernelModules = ["nct6775"];
  # Suppress Rocket Lake CPU M.2 slot (0000:00:06.0) + 990 PRO ASPM AER spam.
  boot.kernelParams = ["pcie_aspm=off"];
  boot.binfmt.emulatedSystems = ["aarch64-linux"];

  my.vfio = {
    enable = true;
    cpu = "intel";
    gpu = "amdgpu";
  };

  services.flatpak.enable = true;
  my.librepods.enable = true;
  services.displayManager.noctalia-greeter.passwordlessSyncUsers = ["chris"];

  sops.age.keyFile = null;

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
