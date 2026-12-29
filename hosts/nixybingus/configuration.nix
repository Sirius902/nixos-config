{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./disko.nix
    ./discord-fex.nix
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/base.nix
    ../../modules/nixos/desktop.nix
    ../../modules/nixos/gaming.nix
    ../../modules/nixos/librepods.nix
  ];

  aurora = {
    desktop = "minimal";
    diag.enable = true;
    flatpak.enable = false;
    openssh.startAtBoot = true;
    # FUTURE(Sirius902) Keep plain LUKS2 passphrase unlock until upstream
    # Aurora Secure Boot matures enough to pair `sepLuks.initrd.enable = true`
    # with an enforcing Stage 1 and `sepLuks.bootChain = "require"`.
    sepLuks.enable = true;
    update.flake = "/home/chris/Dev/nixos#nixybingus";
  };

  my = {
    desktop.enable = true;
    gaming.enable = true;
    micProcessing.enable = false;
    librepods.enable = true;
    memory = {
      enable = true;
      ramGiB = 24;
    };
  };

  # protontricks invokes steam.run-free in 16 KiB pages, bypassing Aurora's
  # 4 KiB userpages Steam wrapper.
  programs.steam.protontricks.enable = false;

  boot.loader = {
    grub.configurationLimit = 25;
    grub.timeoutStyle = "menu";
    timeout = 3;
  };

  services.tailscale.enable = true;
  programs.nix-ld.enable = true;
  programs.gamemode.enable = true;

  # TODO(Sirius902) Drop once upstream aurora-m5-platform-config stops setting
  # HandleLidSwitchDocked=suspend
  # (https://github.com/aurora-silicon/fedora-aurora/issues/1270).
  environment.etc."systemd/logind.conf.d/99-clamshell.conf".text = ''
    [Login]
    HandleLidSwitchDocked=ignore
  '';

  services.displayManager.noctalia-greeter.passwordlessSyncUsers = ["chris"];

  # Mirror aurora.sep's sudo/polkit Touch ID and password re-arm stack on doas.
  security.pam.services.doas = let
    unix = config.security.pam.services.doas.rules.auth.unix;
  in {
    fprintAuth = true;
    rules.auth = {
      unix.control = lib.mkForce "[success=ok new_authtok_reqd=ok default=2]";
      aurora-touchid-rearm = {
        inherit (unix) enable;
        order = unix.order + 1;
        control = "optional";
        modulePath = "${pkgs.aurora-touchid-rearm}/lib/security/pam_aurora_touchid.so";
      };
      aurora-touchid-rearm-done = {
        inherit (unix) enable;
        order = unix.order + 2;
        control = "sufficient";
        modulePath = "${pkgs.pam}/lib/security/pam_permit.so";
      };
    };
  };

  environment.systemPackages = [
    pkgs.fex
    pkgs.waypipe
  ];

  users.users.chris = {
    uid = 1000;
    extraGroups = [
      "nice"
      "librepods"
      "accel"
      "sep-key"
    ];
  };

  home-manager.users.chris = {
    imports = [../../homes/chris];

    home.sessionVariables.PROTON_ENABLE_WAYLAND = "1";

    chris.desktop = {
      enable = true;
      niriOutputs = ''
        output "eDP-1" {
            scale 2
            variable-refresh-rate on-demand=true
        }
      '';
    };

    programs.mangohud = {
      enable = true;
      enableSessionWide = true;
      settings = {
        no_display = true;
        fps_limit = 116;
        fps_limit_method = "early";
      };
    };
  };

  system.stateVersion = "26.11";
}
