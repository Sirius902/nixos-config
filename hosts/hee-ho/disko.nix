{
  imports = [../../modules/nixos/disko/zfs-root.nix];

  my.disko.zfsRoot = {
    enable = true;
    device = "/dev/disk/by-id/ata-Samsung_SSD_860_EVO_1TB_S3Z8NB0K702883P";
    protectedDisks = {
      data1 = {
        device = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_4TB_S7KGNU0X503832Z";
        pool = "data";
      };
      data2 = {
        device = "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_4TB_S7KGNU0X503773W";
        pool = "data";
      };
    };
  };

  disko.devices.zpool.data = {
    type = "zpool";
    mode = "mirror";
    options = {
      ashift = "12";
      autotrim = "on";
    };
    mountpoint = "/media/data";
    rootFsOptions = {
      acltype = "posix";
      atime = "off";
      canmount = "on";
      compression = "zstd";
      dnodesize = "auto";
      mountpoint = "/media/data";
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
      mc = {
        type = "zfs_fs";
        options = {
          canmount = "off";
          mountpoint = "none";
        };
      };
      srv = {
        type = "zfs_fs";
        options = {
          canmount = "off";
          devices = "off";
          exec = "off";
          mountpoint = "/media/data/srv";
          setuid = "off";
        };
      };
    };
  };

  fileSystems."/media/data".enable = false;
}
