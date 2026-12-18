{pkgs, ...}: {
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos/profiles/base.nix
  ];

  boot.kernelPackages = pkgs.linuxPackages;
  boot.loader.grub.enable = false;
  boot.loader.generic-extlinux-compatible = {
    enable = true;
    configurationLimit = 3;
  };

  # /boot is a small fixed partition and most of the kernel's aarch64 device
  # tree set is other vendors' SoCs; unfiltered, a few generations overrun it.
  hardware.deviceTree.filter = "*rpi*.dtb";

  system.build.updateFirmware = let
    fw = "${pkgs.raspberrypifw}/share/raspberrypi/boot";
    uboot = pkgs.ubootRaspberryPi3_64bit;
  in
    pkgs.writeShellScript "update-firmware" ''
      set -euo pipefail
      fwdir=/boot/firmware

      echo "Backing up $fwdir to $fwdir.bak..."
      rm -rf "$fwdir.bak"
      cp -a "$fwdir" "$fwdir.bak"

      echo "Updating firmware..."
      cp ${fw}/bootcode.bin ${fw}/start.elf ${fw}/fixup.dat "$fwdir/"
      cp ${fw}/bcm2710-rpi-3-b.dtb "$fwdir/"
      cp ${uboot}/u-boot.bin "$fwdir/u-boot-rpi3.bin"

      sync
      echo "Done. Reboot to use new firmware."
      echo "If boot fails, restore from $fwdir.bak"
    '';

  hardware.enableRedistributableFirmware = true;

  networking.hostId = "4786fd98";

  services.tailscale = {
    enable = true;
    useRoutingFeatures = "server";
  };

  services.journald.settings.Journal.SystemMaxUse = "100M";

  my.memory = {
    enable = true;
    ramGiB = 1;
    zramAlgorithm = "lz4"; # cheap on the Pi 3's weak cores; ratio matters less than latency here
  };

  environment.systemPackages = [
    pkgs.libraspberrypi
    pkgs.wakeonlan
  ];

  programs.zsh.enable = true;

  users.users.chris = {
    isNormalUser = true;
    shell = pkgs.zsh;
    extraGroups = ["networkmanager" "wheel"];
    openssh.authorizedKeys.keys = import ../../homes/chris/ssh-authorized-keys.nix;
  };

  home-manager.users.chris.imports = [../../homes/chris];

  system.stateVersion = "26.11";
}
