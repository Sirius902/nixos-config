{
  imports = [
    ./disko.nix
    ./discord-fex.nix
    ./hardware-configuration.nix
    ../../modules/nixos/aurora.nix
    ../../modules/nixos/profiles/workstation.nix
  ];

  aurora.update.flake = "/home/chris/Dev/nixos#nixybingus";

  nix.settings = {
    max-jobs = 2;
    cores = 4;
  };

  users.users.chris.uid = 1000;

  home-manager.users.chris = {
    imports = [../../homes/chris/workstation.nix];

    home.sessionVariables.PROTON_ENABLE_WAYLAND = "1";

    # NOTE(Sirius902) Disable speakerguardd-v2's 7.1 spatial wrapper so
    # MacBook Pro Speakers advertises stereo [FL FR] (keeping Apple voicing
    # and V/I protection intact); Wine's 32-bit dsound.dll emits overdriven
    # (+20 dBFS) unclamped floats when initialized against an 8-channel sink.
    xdg.configFile."pipewire/pipewire.conf.d/zz-sgv2-stereo.conf".text = ''
      context.properties = {
        sgv2.spatial.j604 = false
      }
    '';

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
