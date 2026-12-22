{
  config,
  inputs,
  lib,
  ...
}: {
  imports = [inputs.disko.nixosModules.disko];

  boot.zfs.extraPools = ["data"];

  disko.devices = {
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = ["mode=0755" "size=20%"];
    };

    disk.main = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_2TB_S7KHNU0X836333K";
      content = {
        type = "gpt";
        partitions = {
          esp = {
            size = "2G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = ["fmask=0077" "dmask=0077"];
            };
          };
          zfs = {
            size = "100%";
            content = {
              type = "zfs";
              pool = "zroot";
            };
          };
        };
      };
    };

    disk.secondary = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-WDBRPG0010BNC-WRSN_193607A0094A";
      content = {
        type = "gpt";
        partitions.zfs = {
          size = "100%";
          content = {
            type = "zfs";
            pool = "data";
          };
        };
      };
    };

    zpool.zroot = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        acltype = "posix";
        atime = "off";
        canmount = "off";
        compression = "zstd";
        dnodesize = "auto";
        mountpoint = "none";
        xattr = "sa";
      };
      datasets = {
        reserved = {
          type = "zfs_fs";
          options = {
            canmount = "off";
            mountpoint = "none";
            refreservation = "10G";
          };
        };
        nix = {
          type = "zfs_fs";
          mountpoint = "/nix";
          options.mountpoint = "legacy";
        };
        persist = {
          type = "zfs_fs";
          mountpoint = "/persist";
          options.mountpoint = "legacy";
        };
        tmp = {
          type = "zfs_fs";
          mountpoint = "/tmp";
          options = {
            compression = "lz4";
            mountpoint = "legacy";
            sync = "disabled";
          };
          postMountHook = ''
            chmod 1777 ${lib.escapeShellArg "${config.disko.rootMountPoint}/tmp"}
            zfs list -t snapshot -H -o name zroot/tmp@blank >/dev/null 2>&1 || zfs snapshot zroot/tmp@blank
          '';
        };
        var = {
          type = "zfs_fs";
          options = {
            canmount = "off";
            mountpoint = "none";
          };
        };
        "var/lib" = {
          type = "zfs_fs";
          mountpoint = "/var/lib";
          options.mountpoint = "legacy";
        };
        "var/log" = {
          type = "zfs_fs";
          mountpoint = "/var/log";
          options.mountpoint = "legacy";
        };
        "var/cache" = {
          type = "zfs_fs";
          mountpoint = "/var/cache";
          options = {
            compression = "lz4";
            mountpoint = "legacy";
          };
          postMountHook = ''
            zfs list -t snapshot -H -o name zroot/var/cache@blank >/dev/null 2>&1 || zfs snapshot zroot/var/cache@blank
          '';
        };
        "var/tmp" = {
          type = "zfs_fs";
          mountpoint = "/var/tmp";
          options = {
            compression = "lz4";
            mountpoint = "legacy";
          };
          postMountHook = ''
            chmod 1777 ${lib.escapeShellArg "${config.disko.rootMountPoint}/var/tmp"}
            zfs list -t snapshot -H -o name zroot/var/tmp@blank >/dev/null 2>&1 || zfs snapshot zroot/var/tmp@blank
          '';
        };
        home = {
          type = "zfs_fs";
          mountpoint = "/home";
        };
        "home/chris" = {
          type = "zfs_fs";
          mountpoint = "/home/chris";
          postMountHook = ''
            chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
            chmod 0700 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris"}
          '';
        };
        "home/chris/.cache" = {
          type = "zfs_fs";
          mountpoint = "/home/chris/.cache";
          options.compression = "lz4";
          postMountHook = ''
            chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/home/chris/.cache"}
            zfs list -t snapshot -H -o name zroot/home/chris/.cache@blank >/dev/null 2>&1 || zfs snapshot zroot/home/chris/.cache@blank
          '';
        };
      };
    };

    zpool.data = {
      type = "zpool";
      options = {
        ashift = "12";
        autotrim = "on";
      };
      rootFsOptions = {
        acltype = "posix";
        atime = "off";
        compression = "zstd";
        dnodesize = "auto";
        mountpoint = "/media/data";
        xattr = "sa";
      };
      mountpoint = "/media/data";
      datasets = {
        __root.postMountHook = ''
          chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/data"}
        '';
        reserved = {
          type = "zfs_fs";
          options = {
            canmount = "off";
            mountpoint = "none";
            refreservation = "10G";
          };
        };
        steam = {
          type = "zfs_fs";
          mountpoint = "/media/steam";
          postMountHook = ''
            mkdir -p ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/steam/steamapps"}
            chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/steam"} ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/steam/steamapps"}
          '';
        };
        "steam/compatdata" = {
          type = "zfs_fs";
          mountpoint = "/media/steam/steamapps/compatdata";
          postMountHook = ''
            chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/steam/steamapps/compatdata"}
          '';
        };
        "steam/shadercache" = {
          type = "zfs_fs";
          mountpoint = "/media/steam/steamapps/shadercache";
          options.compression = "lz4";
          postMountHook = ''
            chown 1000:100 ${lib.escapeShellArg "${config.disko.rootMountPoint}/media/steam/steamapps/shadercache"}
            zfs list -t snapshot -H -o name data/steam/shadercache@blank >/dev/null 2>&1 || zfs snapshot data/steam/shadercache@blank
          '';
        };
      };
    };
  };

  fileSystems = {
    "/persist".neededForBoot = true;
    "/var/lib".neededForBoot = true;
    "/var/log".neededForBoot = true;
    "/var/cache".neededForBoot = true;
    "/var/tmp".neededForBoot = true;

    # Native ZFS datasets are mounted by zfs-mount.service; suppress disko's
    # fstab entries so systemd .mount units don't race `zfs mount -a`.
    "/home".enable = false;
    "/home/chris".enable = false;
    "/home/chris/.cache".enable = false;
    "/media/data".enable = false;
    "/media/steam".enable = false;
    "/media/steam/steamapps/compatdata".enable = false;
    "/media/steam/steamapps/shadercache".enable = false;
  };

  # zroot is imported in stage 1 (initrd); roll zroot/tmp back to @blank before
  # stage 2 mounts /tmp for an O(1) wipe without walking the directory tree.
  systemd.services.zfs-rollback-tmp = {
    description = "Roll back zroot/tmp to @blank";
    wantedBy = ["tmp.mount"];
    before = ["tmp.mount"];
    restartIfChanged = false;
    stopIfChanged = false;
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathIsDirectory = "/sys/module/zfs";
      ConditionPathIsMountPoint = "!/tmp";
      RefuseManualStart = true;
      RefuseManualStop = true;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe' config.boot.zfs.package "zfs"} rollback -r zroot/tmp@blank";
    };
  };
}
