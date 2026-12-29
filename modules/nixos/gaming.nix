{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.gaming;
in {
  options.my.gaming.enable = lib.mkEnableOption "gaming system support";

  config = lib.mkIf cfg.enable {
    boot.kernelModules = ["ntsync"];

    programs.steam = {
      enable = true;
      remotePlay.openFirewall = true;
      localNetworkGameTransfers.openFirewall = true;
      protontricks.enable = lib.mkDefault (lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.protontricks);
      extraCompatPackages = lib.mkDefault (
        lib.filter (lib.meta.availableOn pkgs.stdenv.hostPlatform) [pkgs.proton-wineland-v3-bin]
      );
      extraPackages =
        [
          pkgs.mangohud
          pkgs.savesync
        ]
        ++ lib.optional config.programs.niri.enable config.programs.niri.package;
    };

    programs.gamescope = {
      enable = true;
      enableWsi = true;
      env.DISABLE_MANGOHUD = "1";
    };

    # melonds LAN ports
    networking.firewall.allowedUDPPorts = [7063 7064];

    # NOTE(Sirius902) We can't use `services.udev.extraRules` here as `uaccess` won't work properly.
    # https://github.com/NixOS/nixpkgs/issues/210856
    services.udev.packages = [
      pkgs.gcfeederd
      (pkgs.writeTextFile {
        name = "switch2-gc-rules";
        text = ''
          # Nintendo GameCube Controller
          SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="057e", ATTR{idProduct}=="2073", TAG+="uaccess"
        '';
        destination = "/lib/udev/rules.d/50-switch2-gc.rules";
      })
      (pkgs.writeTextFile {
        name = "switch-rules";
        text = ''
          # Nintendo Switch RCM
          SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="0955", ATTR{idProduct}=="7321", TAG+="uaccess"
        '';
        destination = "/lib/udev/rules.d/50-switch.rules";
      })
      (pkgs.writeTextFile {
        name = "electromodder-rules";
        text = ''
          # Electromodder Adapter V2
          SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", TAG+="uaccess"
        '';
        destination = "/lib/udev/rules.d/50-electromodder.rules";
      })
    ];
  };
}
