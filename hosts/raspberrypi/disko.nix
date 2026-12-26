{
  config,
  inputs,
  lib,
  ...
}: let
  f2fsMountOptions = [
    "compress_algorithm=zstd"
    "compress_chksum"
    "atgc"
    "gc_merge"
    "noatime"
  ];

  mkF2fs = {
    label,
    mountpoint,
    postMountHook ? "",
  }: {
    type = "filesystem";
    format = "f2fs";
    extraArgs = [
      "-f"
      "-O"
      "extra_attr,inode_checksum,sb_checksum,compression"
      "-l"
      label
    ];
    inherit mountpoint postMountHook;
    mountOptions = f2fsMountOptions;
  };
in {
  imports = [inputs.disko.nixosModules.disko];

  disko.checkScripts = true;

  disko.devices = {
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = ["mode=0755" "size=20%"];
    };

    disk.sd = {
      type = "disk";
      device = "/dev/disk/by-id/mmc-FD4Q9_0x2aa75e35";
      content = {
        type = "gpt";
        # Pi 3's BCM2837 ROM only reads MBR; expose firmware and boot in the
        # hybrid MBR slots ahead of the protective 0xEE entry.
        efiGptPartitionFirst = false;
        partitions = {
          firmware = {
            priority = 1;
            size = "128M";
            type = "0700";
            hybrid = {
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
            size = "1G";
            type = "8300";
            # Legacy BIOS Bootable bit so U-Boot scans this GPT partition for extlinux.conf.
            attributes = [2];
            hybrid = {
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
          lvm = {
            size = "100%";
            type = "8E00";
            content = {
              type = "lvm_pv";
              vg = "nixos-sd";
            };
          };
        };
      };
    };

    lvm_vg."nixos-sd" = {
      type = "lvm_vg";
      lvs = {
        nix = {
          size = "32G";
          content = mkF2fs {
            label = "NIX";
            mountpoint = "/nix";
          };
        };
        var = {
          size = "16G";
          content = mkF2fs {
            label = "VAR";
            mountpoint = "/var";
          };
        };
        home = {
          size = "8G";
          content = mkF2fs {
            label = "HOME";
            mountpoint = "/home/chris";
            postMountHook = ''
              chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
              chmod 0700 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
            '';
          };
        };
        persist = {
          size = "2G";
          content = mkF2fs {
            label = "PERSIST";
            mountpoint = "/persist";
          };
        };
      };
    };
  };

  fileSystems = {
    "/persist".neededForBoot = true;
    "/var".neededForBoot = true;

    # Mount by filesystem label so both the live MBR SD card and a fresh
    # hybrid-GPT disko install resolve /boot and /boot/firmware identically.
    "/boot".device = lib.mkForce "/dev/disk/by-label/BOOT";
    # FAT32 has no journal and Linux never needs /boot/firmware after U-Boot
    # hands off; don't drop a headless Pi into emergency mode on a dirty bit.
    "/boot/firmware" = {
      device = lib.mkForce "/dev/disk/by-label/FIRMWARE";
      options = ["nofail"];
    };

    # External USB storage stays outside disko.devices.disk so SD reinstalls
    # neither require it attached nor risk wiping it.
    "/media/storage" = {
      device = "/dev/disk/by-label/STORAGE";
      fsType = "btrfs";
      options = ["compress=zstd" "noatime" "nofail"];
    };
  };
}
