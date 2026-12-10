{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.desktop;
in {
  config = lib.mkIf cfg.enable {
    programs.niri = {
      enable = true;
      useNautilus = false;
    };

    xdg.portal = {
      extraPortals = [pkgs.luciole];
      config.niri."org.freedesktop.impl.portal.FileChooser" = lib.mkForce "luciole";
    };

    programs.noctalia = {
      enable = true;
      recommendedServices.enable = true;
    };

    services.gvfs.enable = true;
    services.avahi.enable = lib.mkDefault true;

    environment.systemPackages = with pkgs; [
      cosmic-icons
      cosmic-monitor
      fuzzel
      luciole
      xwayland-satellite
    ];

    home-manager.users = lib.genAttrs config.my.homeUsers (_: {
      imports = [
        ../../home/cursor.nix
        ../../home/niri.nix
      ];
    });
  };
}
