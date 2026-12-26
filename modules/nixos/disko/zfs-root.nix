{
  config,
  inputs,
  lib,
  ...
}: let
  cfg = config.my.disko.zfsRoot;
in {
  imports = [inputs.disko.nixosModules.disko];

  options.my.disko.zfsRoot = {
    enable = lib.mkEnableOption "standard impermanent tmpfs + ZFS root disko layout";

    device = lib.mkOption {
      type = lib.types.str;
      description = "Disk device path (by-id) for the ESP and zroot pool.";
    };

    espSize = lib.mkOption {
      type = lib.types.str;
      default = "2G";
      description = "Size of the EFI System Partition.";
    };

    reservedSize = lib.mkOption {
      type = lib.types.str;
      default = "10G";
      description = "Refreservation for zroot/reserved.";
    };

    protectedDisks = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          device = lib.mkOption {
            type = lib.types.str;
            description = "Disk device path (by-id).";
          };
          pool = lib.mkOption {
            type = lib.types.str;
            description = "ZFS pool name.";
          };
        };
      });
      default = {};
      description = "Whole-disk ZFS data disks left untouched by OS reinstalls.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.zfs.extraPools = lib.unique (map (d: d.pool) (lib.attrValues cfg.protectedDisks));

    disko.checkScripts = lib.mkDefault true;

    disko.devices = {
      nodev."/" = {
        fsType = "tmpfs";
        mountOptions = ["mode=0755" "size=20%"];
      };

      disk =
        {
          main = {
            type = "disk";
            inherit (cfg) device;
            content = {
              type = "gpt";
              partitions = {
                esp = {
                  size = cfg.espSize;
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
        }
        # Omit gpt: disko relabels GPT partitions even with destroy = false and
        # only skips zpool create -f on whole-disk PTUUID.
        // lib.mapAttrs (_: d: {
          type = "disk";
          inherit (d) device;
          destroy = false;
          content = {
            type = "zfs";
            inherit (d) pool;
          };
        })
        cfg.protectedDisks;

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
              refreservation = cfg.reservedSize;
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
            options = {
              canmount = "off";
              mountpoint = "/home";
            };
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
    };

    fileSystems = {
      "/persist".neededForBoot = true;
      "/var/lib".neededForBoot = true;
      "/var/log".neededForBoot = true;
      "/var/cache".neededForBoot = true;
      "/var/tmp".neededForBoot = true;

      # Native ZFS datasets are mounted by zfs-mount.service; suppress disko's
      # fstab entries so systemd .mount units don't race `zfs mount -a`.
      "/home/chris".enable = false;
      "/home/chris/.cache".enable = false;
    };
  };
}
