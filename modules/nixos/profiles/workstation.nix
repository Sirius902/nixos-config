{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./standard.nix
    ../desktop.nix
    ../gaming.nix
    ../librepods.nix
    ../virtualization.nix
    ../gpu.nix
    ../vfio.nix
  ];

  my.desktop.enable = true;
  my.gaming.enable = true;
  my.virtualization.enable = true;

  my.gpu = lib.mkDefault "amd";
  my.librepods.enable = lib.mkDefault true;
  my.secureBoot.enable = lib.mkDefault true;

  boot.binfmt.emulatedSystems = lib.mkDefault ["aarch64-linux"];

  services.displayManager.noctalia-greeter.passwordlessSyncUsers = lib.mkDefault ["chris"];
  services.tailscale.enable = lib.mkDefault true;
  services.ratbagd.enable = lib.mkDefault true;

  # For wgnord
  services.resolved.enable = true;
  services.wgnord.enable = true;

  # The Nommo V2 X's playback volume is linear in voltage but reports a dB
  # range; the kernel's own entry for it sets only mixer_playback_min_mute.
  boot.extraModprobeConfig = ''
    options snd-usb-audio quirk_flags=1532:055e:mixer_playback_linear_vol
  '';

  hardware.keyboard.zsa.enable = true;

  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "moonlander-no-joystick-rules";
      text = ''
        # ZSA Moonlander Mark I - prevent keyboard from appearing as joystick, causes issues in Dark Souls II
        SUBSYSTEM=="input", ATTRS{idVendor}=="3297", ATTRS{idProduct}=="1969", ENV{ID_INPUT_JOYSTICK}=="?*", ENV{ID_INPUT_JOYSTICK}=""
        SUBSYSTEM=="input", ATTRS{idVendor}=="3297", ATTRS{idProduct}=="1969", KERNEL=="js[0-9]*", MODE="0000", ENV{ID_INPUT_JOYSTICK}=""
      '';
      destination = "/lib/udev/rules.d/60-moonlander-no-joystick.rules";
    })
  ];

  programs.coolercontrol.enable = true;

  users.users.chris.extraGroups =
    ["libvirtd" "nice"]
    ++ lib.optional config.my.librepods.enable "librepods";

  environment.systemPackages =
    [
      pkgs.remmina
      pkgs.waypipe
      pkgs.wgnord
    ]
    ++ lib.optional config.services.ratbagd.enable pkgs.piper;
}
