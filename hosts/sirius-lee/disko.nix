{
  config,
  lib,
  ...
}: {
  imports = [../../modules/nixos/disko/zfs-root.nix];

  my.disko.zfsRoot = {
    enable = true;
    device = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_4TB_S7KGNU0Y601621X";
  };

  boot.zfs.extraPools = ["futomaki"];

  disko.devices = {
    disk.secondary = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_4TB_S7KGNJ0X156190Y";
      content = {
        type = "gpt";
        partitions.zfs = {
          size = "100%";
          content = {
            type = "zfs";
            pool = "futomaki";
          };
        };
      };
    };

    zpool.futomaki = {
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
            zfs list -t snapshot -H -o name futomaki/steam/shadercache@blank >/dev/null 2>&1 || zfs snapshot futomaki/steam/shadercache@blank
          '';
        };
      };
    };
  };

  fileSystems = {
    "/media/steam".enable = false;
    "/media/steam/steamapps/compatdata".enable = false;
    "/media/steam/steamapps/shadercache".enable = false;
  };
}
