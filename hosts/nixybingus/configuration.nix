{
  imports = [
    ./disko.nix
    ./discord-fex.nix
    ./hardware-configuration.nix
    ../../modules/nixos/aurora.nix
    ../../modules/nixos/profiles/workstation.nix
  ];

  aurora.update.flake = "/home/chris/Dev/nixos#nixybingus";

  my.memory = {
    enable = true;
    ramGiB = 24;
  };

  users.users.chris.uid = 1000;

  home-manager.users.chris = {
    imports = [../../homes/chris/workstation.nix];

    home.sessionVariables.PROTON_ENABLE_WAYLAND = "1";

    chris = {
      desktop.niriOutputs = ''
        output "eDP-1" {
            scale 2
            variable-refresh-rate on-demand=true
        }
      '';
      games.fpsLimit = 116;
    };
  };

  system.stateVersion = "26.11";
}
