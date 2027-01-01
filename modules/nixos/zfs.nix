{
  config,
  lib,
  ...
}: let
  hasZfsTmp =
    config.boot.zfs.enabled
    && config.fileSystems ? "/tmp"
    && config.fileSystems."/tmp".fsType == "zfs";
in {
  options.my.zfs = {
    rollbackTmp.enable = lib.mkOption {
      type = lib.types.bool;
      default = hasZfsTmp;
      description = "Roll back the ZFS /tmp dataset to @blank on boot before tmp.mount.";
    };

    arcMaxGiB = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 16;
      description = "ZFS ARC cap in GiB via modprobe (null leaves ARC uncapped).";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (config.my.zfs.arcMaxGiB != null) {
      assertions = [
        {
          assertion = config.boot.zfs.enabled;
          message = "my.zfs.arcMaxGiB requires boot.zfs.enabled.";
        }
      ];

      boot.extraModprobeConfig = "options zfs zfs_arc_max=${toString (config.my.zfs.arcMaxGiB * 1024 * 1024 * 1024)}";
    })

    (lib.mkIf config.my.zfs.rollbackTmp.enable {
      assertions = [
        {
          assertion = hasZfsTmp;
          message = "my.zfs.rollbackTmp.enable requires boot.zfs.enabled and a ZFS fileSystems.\"/tmp\".";
        }
        {
          assertion = !(hasZfsTmp && (config.fileSystems."/tmp".neededForBoot or false));
          message = "my.zfs.rollbackTmp.enable requires fileSystems.\"/tmp\".neededForBoot = false so stage 1 does not mount /tmp before rollback.";
        }
      ];
    })

    (lib.mkIf config.boot.zfs.enabled (lib.mkMerge [
      {
        # Upstream ships /dev/zfs at 0666, and the ioctl path unpacks the caller's
        # nvlist before it checks authorization. Group-gate the device permanently;
        # 2.4.4 fixed the capability checks, not the mode.
        users.groups.zfs-admin = {};

        # Repeat static_node so udevd keeps 0660 across rule-change restarts;
        # udevd's startup pass only applies perms on the same rule line.
        services.udev.extraRules = ''
          KERNEL=="zfs", OWNER:="root", GROUP:="zfs-admin", MODE:="0660", OPTIONS+="static_node=zfs"
        '';
      }

      (lib.mkIf (config.my.zfs.rollbackTmp.enable && hasZfsTmp) {
        # Assumes /tmp's pool is imported in stage 1 (initrd) and /tmp is mounted
        # in stage 2 (neededForBoot = false), rolling back to @blank before
        # tmp.mount for an O(1) wipe without walking the directory tree.
        systemd.services.zfs-rollback-tmp = {
          description = "Roll back ${config.fileSystems."/tmp".device} to @blank";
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
            ExecStart = "${lib.getExe' config.boot.zfs.package "zfs"} rollback -r ${config.fileSystems."/tmp".device}@blank";
          };
        };
      })

      (lib.mkIf config.services.sanoid.enable {
        # sanoid snapshots as an unprivileged DynamicUser, so it needs the device;
        # deny it namespaces so that access can't become pool-wide authority.
        systemd.services.sanoid.serviceConfig = {
          SupplementaryGroups = ["zfs-admin"];
          RestrictNamespaces = true;
        };
      })
    ]))
  ];
}
