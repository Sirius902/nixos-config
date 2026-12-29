{
  imports = [
    ./disko.nix
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/desktop-pc.nix
  ];

  networking.hostId = "1a14084a";

  my.zfs.arcMaxGiB = 8;

  nix.settings = {
    max-jobs = 2;
    cores = 6;
  };

  boot.kernelModules = ["nct6775"];
  # Suppress Rocket Lake CPU M.2 slot (0000:00:06.0) + 990 PRO ASPM AER spam.
  boot.kernelParams = ["pcie_aspm=off"];

  my.vfio = {
    enable = true;
    cpu = "intel";
    gpu = "amdgpu";
  };

  home-manager.users.chris = {
    imports = [
      ../../homes/chris/workstation.nix
      ../../modules/home/games/x86.nix
    ];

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
