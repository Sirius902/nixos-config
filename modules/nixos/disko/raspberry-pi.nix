{
  config,
  inputs,
  lib,
  ...
}: let
  cfg = config.my.disko.raspberryPi;
  ramGiB = config.my.memory.ramGiB or null;

  mkSubvol = mountpoint: {
    inherit mountpoint;
    mountOptions = cfg.btrfsMountOptions;
  };
in {
  imports = [
    inputs.disko.nixosModules.disko
    ../raspberry-pi.nix
  ];

  options.my.disko.raspberryPi = {
    enable = lib.mkEnableOption "standard impermanent tmpfs + Btrfs Raspberry Pi disko layout";

    device = lib.mkOption {
      type = lib.types.str;
      description = "Disk device path (by-id) for firmware, boot, and Btrfs root partitions.";
    };

    firmwareSize = lib.mkOption {
      type = lib.types.str;
      default = "128M";
      description = "Size of the FAT32 /boot/firmware partition.";
    };

    bootSize = lib.mkOption {
      type = lib.types.str;
      default = "1G";
      description = "Size of the ext4 /boot partition.";
    };

    hybridMbr = lib.mkOption {
      type = lib.types.bool;
      default =
        config.my.raspberryPi.model
        != null
        && {
          pi3 = true;
          pi4 = false;
        }.${
          config.my.raspberryPi.model
        };
      defaultText = lib.literalMD "`true` on MBR-only boot ROMs (`pi3`), `false` on GPT-capable ROMs (`pi4`)";
      description = "Expose firmware and boot partitions in a hybrid MBR for MBR-only Pi boot ROMs.";
    };

    tmpOnDisk = lib.mkOption {
      type = lib.types.bool;
      default = ramGiB == null || ramGiB <= 2;
      defaultText = lib.literalMD "`true` when `my.memory.ramGiB` is unset or ≤ 2 GiB, `false` otherwise";
      description = "Back /tmp with a @tmp Btrfs subvolume instead of a dedicated tmpfs.";
    };

    btrfsCompression = lib.mkOption {
      type = lib.types.str;
      default = "zstd";
      example = "zstd:1";
      description = "Btrfs compression mount value (`compress=<value>`).";
    };

    btrfsMountOptions = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "compress=${cfg.btrfsCompression}"
        "noatime"
        "commit=120"
        "discard=async"
      ];
      defaultText = lib.literalMD ''`["compress=<btrfsCompression>" "noatime" "commit=120" "discard=async"]`'';
      description = "Mount options applied to every Btrfs subvolume.";
    };
  };

  # TODO(Sirius902) Switch hosts/raspberrypi (Pi 3B) onto this module on its
  # next reinstall, replacing hosts/raspberrypi/disko.nix (pinning
  # services.btrfs.autoScrub.fileSystems if /media/storage stays optional).
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.my.raspberryPi.model != null;
        message = "my.disko.raspberryPi requires my.raspberryPi.model to be set.";
      }
    ];

    disko.checkScripts = lib.mkDefault true;

    boot.tmp =
      if cfg.tmpOnDisk
      then {cleanOnBoot = lib.mkDefault true;}
      else {useTmpfs = lib.mkDefault true;};

    services.btrfs.autoScrub.enable = lib.mkDefault true;

    disko.devices = {
      nodev."/" = {
        fsType = "tmpfs";
        mountOptions = ["mode=0755" "size=20%"];
      };

      disk.main = {
        type = "disk";
        inherit (cfg) device;
        content = {
          type = "gpt";
          efiGptPartitionFirst = lib.mkIf cfg.hybridMbr false;
          partitions = {
            firmware = {
              priority = 1;
              size = cfg.firmwareSize;
              type = "0700";
              hybrid = lib.mkIf cfg.hybridMbr {
                mbrPartitionType = "0x0c";
                mbrBootableFlag = false;
              };
              content = {
                type = "filesystem";
                format = "vfat";
                extraArgs = ["-F" "32" "-n" "FIRMWARE"];
                mountpoint = "/boot/firmware";
                mountOptions = ["fmask=0077" "dmask=0077"];
                postMountHook = ''
                  if [ ! -e ${lib.escapeShellArg "${config.disko.rootMountPoint}/boot/firmware/config.txt"} ]; then
                    cp -rL --no-preserve=ownership,mode ${lib.escapeShellArg "${config.system.build.firmware}/."} ${lib.escapeShellArg "${config.disko.rootMountPoint}/boot/firmware/"}
                  fi
                '';
              };
            };

            boot = {
              priority = 2;
              size = cfg.bootSize;
              type = "8300";
              # Legacy BIOS Bootable bit so U-Boot scans this GPT partition for extlinux.conf.
              attributes = [2];
              hybrid = lib.mkIf cfg.hybridMbr {
                mbrPartitionType = "0x83";
                mbrBootableFlag = true;
              };
              content = {
                type = "filesystem";
                format = "ext4";
                extraArgs = ["-L" "BOOT"];
                mountpoint = "/boot";
              };
            };

            root = {
              size = "100%";
              type = "8300";
              content = {
                type = "btrfs";
                extraArgs = ["-f" "-L" "ROOT"];
                subvolumes =
                  {
                    "@nix" = mkSubvol "/nix";
                    "@persist" = mkSubvol "/persist";
                    "@var" = mkSubvol "/var";
                    "@home" = mkSubvol "/home/chris";
                  }
                  // lib.optionalAttrs cfg.tmpOnDisk {
                    "@tmp" = mkSubvol "/tmp";
                  };
                # disko wraps every subvolume mount with this hook, so guard
                # each target with findmnt before touching permissions.
                postMountHook =
                  ''
                    if findmnt -M ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"} >/dev/null 2>&1; then
                      chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
                      chmod 0700 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
                    fi
                  ''
                  + lib.optionalString cfg.tmpOnDisk ''
                    if findmnt -M ${lib.escapeShellArg "${config.disko.rootMountPoint}/tmp"} >/dev/null 2>&1; then
                      chmod 1777 ${lib.escapeShellArg "${config.disko.rootMountPoint}/tmp"}
                    fi
                  '';
              };
            };
          };
        };
      };
    };

    fileSystems = {
      "/persist".neededForBoot = true;
      "/var".neededForBoot = true;
      # FAT32 has no journal and Linux never needs /boot/firmware after U-Boot
      # hands off; don't drop a headless Pi into emergency mode on a dirty bit.
      "/boot/firmware".options = ["nofail"];
    };
  };
}
