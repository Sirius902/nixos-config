{
  config,
  lib,
  pkgs,
  ...
}: {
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

  services.flatpak.enable = true;
  programs.librepods.enable = true;
  # TODO(Sirius902) Drop once librepods drops its cap_net_admin GUI wrapper or
  # xdg-desktop-portal allows Settings reads for dumpable=0 processes; gtk3
  # reads gtk-3.0/settings.ini directly and librepods opens no file dialogs.
  security.wrappers.librepods.source = lib.mkForce (
    lib.getExe (
      pkgs.runCommand "librepods-gtk3" {
        nativeBuildInputs = [pkgs.makeBinaryWrapper];
        meta.mainProgram = "librepods";
      } ''
        mkdir -p $out/bin
        makeWrapper ${lib.getExe pkgs.librepods} $out/bin/librepods \
          --inherit-argv0 \
          --set QT_QPA_PLATFORMTHEME gtk3
      ''
    )
  );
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

    # LibrePods writes its own autostart entry pointing at the unwrapped store
    # binary, which lacks programs.librepods's cap_net_admin wrapper.
    xdg.configFile."autostart/librepods.desktop" = {
      force = true;
      text = ''
        [Desktop Entry]
        Type=Application
        Name=LibrePods
        Exec=${config.security.wrapperDir}/librepods --hide
        Icon=librepods
      '';
    };
  };

  system.stateVersion = "26.11";
}
