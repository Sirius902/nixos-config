{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.raspberryPi;

  models = {
    pi3 = {
      fwFiles = [
        "bootcode.bin"
        "start.elf"
        "fixup.dat"
        "bcm2710-rpi-3-b.dtb"
      ];
      extraFiles = {
        "u-boot-rpi3.bin" = "${pkgs.ubootRaspberryPi3_64bit}/u-boot.bin";
      };
      baseConfigTxt = ''
        kernel=u-boot-rpi3.bin
        arm_64bit=1
        enable_uart=1
        avoid_warnings=1
        # Otherwise the serial output will be garbled.
        core_freq=250
      '';
    };

    pi4 = {
      fwFiles = [
        "start4.elf"
        "fixup4.dat"
        "bcm2711-rpi-4-b.dtb"
      ];
      extraFiles = {
        "armstub8-gic.bin" = "${pkgs.raspberrypi-armstubs}/armstub8-gic.bin";
        "u-boot-rpi4.bin" = "${pkgs.ubootRaspberryPi4_64bit}/u-boot.bin";
      };
      baseConfigTxt = ''
        kernel=u-boot-rpi4.bin
        arm_64bit=1
        enable_uart=1
        avoid_warnings=1
        enable_gic=1
        armstub=armstub8-gic.bin
        disable_overscan=1
        arm_boost=1
      '';
    };
  };

  model = models.${cfg.model};

  configTxt = pkgs.writeText "config.txt" (
    model.baseConfigTxt
    + lib.optionalString (cfg.extraConfigTxt != "") ("\n" + cfg.extraConfigTxt)
  );

  firmware = let
    fwSrc = "${pkgs.raspberrypifw}/share/raspberrypi/boot";
  in
    pkgs.runCommandLocal "raspberrypi-firmware-${cfg.model}" {} ''
      mkdir -p $out
      ${lib.concatMapStringsSep "\n" (file: "install -Dm644 ${fwSrc}/${file} $out/${file}") model.fwFiles}
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (dest: src: "install -Dm644 ${src} $out/${dest}") model.extraFiles)}
      install -Dm644 ${configTxt} $out/config.txt
    '';

  updateFirmware = pkgs.writeShellApplication {
    name = "update-firmware";
    runtimeInputs = [pkgs.coreutils pkgs.findutils pkgs.util-linux];
    text = ''
      if [ "$(id -u)" -ne 0 ]; then
        echo "update-firmware must be run as root" >&2
        exit 1
      fi

      fwdir=/boot/firmware
      backup=/var/backups/raspberrypi-firmware

      mountpoint -q "$fwdir" || {
        echo "$fwdir is not mounted" >&2
        exit 1
      }

      echo "Backing up $fwdir to $backup..."
      mkdir -p /var/backups
      rm -rf "$backup.new"
      cp -a "$fwdir" "$backup.new"
      sync
      rm -rf "$backup.old"
      if [ -e "$backup" ]; then
        mv "$backup" "$backup.old"
      fi
      mv "$backup.new" "$backup"
      rm -rf "$backup.old"
      sync

      echo "Updating firmware for ${cfg.model}..."
      cp -rL --no-preserve=ownership,mode ${firmware}/. "$fwdir/"
      sync
      while IFS= read -r -d "" entry; do
        name=''${entry#"$fwdir/"}
        if [ ! -e "${firmware}/$name" ]; then
          rm -rf -- "$entry"
        fi
      done < <(find "$fwdir" -mindepth 1 -maxdepth 1 -print0)
      sync

      echo "Done. Reboot to use new firmware."
      echo "If boot fails, restore from $backup"
    '';
  };
in {
  options.my.raspberryPi = {
    model = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum ["pi3" "pi4"]);
      default = null;
      description = "Raspberry Pi board model for extlinux boot and firmware generation.";
    };

    extraConfigTxt = lib.mkOption {
      type = lib.types.lines;
      default = "";
      description = "Extra lines appended to the generated /boot/firmware/config.txt.";
    };
  };

  config = lib.mkIf (cfg.model != null) {
    boot.loader.grub.enable = false;
    boot.loader.generic-extlinux-compatible = {
      enable = true;
      configurationLimit = lib.mkDefault 3;
    };

    # /boot is a small fixed partition and most of the kernel's aarch64 device
    # tree set is other vendors' SoCs; unfiltered, a few generations overrun it.
    hardware.deviceTree.filter = "*rpi*.dtb";
    hardware.enableRedistributableFirmware = true;

    system.build = {
      inherit firmware updateFirmware;
    };

    environment.systemPackages = [
      pkgs.libraspberrypi
      updateFirmware
    ];
  };
}
