{pkgs, ...}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/workstation.nix
  ];

  networking.hostId = "1a14084a";

  my.memory = {
    enable = true;
    ramGiB = 32;
  };

  boot.zfs.requestEncryptionCredentials = false;

  my.vfio = {
    enable = true;
    cpu = "intel";
  };

  my.rnnoise.micNodeName = "alsa_input.usb-Razer_Inc_Razer_Seiren_Mini_UC2306L03301805-00.mono-fallback";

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
  };

  system.stateVersion = "26.11";
}
