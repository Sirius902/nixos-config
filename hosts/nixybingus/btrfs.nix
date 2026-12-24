{
  lib,
  pkgs,
  utils,
  ...
}: let
  # Populated by `./migrate-btrfs.sh` after the Aurora Installer formats the disk.
  luksUUID = "00000000-0000-0000-0000-000000000000";
  btrfsUUID = "00000000-0000-0000-0000-000000000000";
  bootUUID = "00000000-0000-0000-0000-000000000000";
  efiUUID = "0000-0000";

  btrfsDevice = "/dev/disk/by-uuid/${btrfsUUID}";
  btrfsOpts = [
    "compress=zstd:1"
    "noatime"
    "ssd"
    "discard=async"
  ];
  btrfsOptsCsv = lib.concatStringsSep "," btrfsOpts;
  mkSubvol = subvol: neededForBoot: {
    device = btrfsDevice;
    fsType = "btrfs";
    options = ["subvol=${subvol}"] ++ btrfsOpts;
    inherit neededForBoot;
  };
in {
  system.preSwitchChecks.nixybingus-uuids = ''
    case "$2" in
      switch|boot)
        if [ ${lib.escapeShellArg luksUUID} = "00000000-0000-0000-0000-000000000000" ] \
          || [ ${lib.escapeShellArg btrfsUUID} = "00000000-0000-0000-0000-000000000000" ] \
          || [ ${lib.escapeShellArg bootUUID} = "00000000-0000-0000-0000-000000000000" ] \
          || [ ${lib.escapeShellArg efiUUID} = "0000-0000" ]; then
          echo "error: replace placeholder UUIDs in hosts/nixybingus/btrfs.nix before switching (run hosts/nixybingus/migrate-btrfs.sh)" >&2
          exit 1
        fi
        ;;
    esac
  '';

  boot.initrd.luks.devices.cryptroot = {
    device = "/dev/disk/by-uuid/${luksUUID}";
    allowDiscards = true;
    bypassWorkqueues = true;
  };

  boot.loader.efi.efiSysMountPoint = "/boot/efi";

  # GRUB probing other disks or NVMe namespaces can wedge U-Boot; pin its EFI
  # core image to this install's /boot and ESP UUIDs on the startup disk only.
  boot.loader.grub.extraInstallCommands = let
    grubEfi = pkgs.grub2_efi;
  in ''
    ${pkgs.python3.interpreter} ${pkgs.aurora-firstboot}/lib/aurora/aurora-harden-grub / --flavor arch \
      --boot-uuid ${bootUUID} --efi-uuid ${efiUUID} \
      --grub-mkimage ${grubEfi}/bin/grub-mkimage --grub-modules ${grubEfi}/lib/grub/arm64-efi
  '';

  fileSystems = {
    "/" = {
      fsType = "tmpfs";
      options = ["mode=0755" "size=20%"];
    };

    "/boot" = {
      device = "/dev/disk/by-uuid/${bootUUID}";
      fsType = "ext4";
    };

    "/boot/efi" = {
      device = "/dev/disk/by-uuid/${efiUUID}";
      fsType = "vfat";
      options = ["fmask=0077" "dmask=0077"];
    };

    "/nix" = mkSubvol "@nix" false;
    "/persist" = mkSubvol "@persist" true;
    "/tmp" = mkSubvol "@tmp" false;
    "/var/lib" = mkSubvol "@var-lib" true;
    "/var/log" = mkSubvol "@var-log" true;
    "/var/cache" = mkSubvol "@var-cache" true;
    "/var/tmp" = mkSubvol "@var-tmp" true;
    "/home/chris" = mkSubvol "@home-chris" false;
    "/home/chris/.cache" = mkSubvol "@home-chris-cache" false;
    "/media/steam" = mkSubvol "@steam" false;
    "/media/steam/steamapps/compatdata" = mkSubvol "@steam-compatdata" false;
    "/media/steam/steamapps/shadercache" = mkSubvol "@steam-shadercache" false;
  };

  # Roll @tmp back to its read-only @tmp-blank snapshot before tmp.mount for an
  # O(1) wipe without walking the directory tree.
  systemd.services.btrfs-rollback-tmp = let
    devUnit = "${utils.escapeSystemdPath btrfsDevice}.device";
  in {
    description = "Reset @tmp from @tmp-blank";
    wantedBy = ["tmp.mount"];
    before = ["tmp.mount"];
    after = [devUnit];
    requires = [devUnit];
    restartIfChanged = false;
    stopIfChanged = false;
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathIsMountPoint = "!/tmp";
      RefuseManualStart = true;
      RefuseManualStop = true;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "btrfs-rollback-tmp" ''
        set -euo pipefail
        mnt=$(${pkgs.coreutils}/bin/mktemp -d /run/btrfs-tmp-rollback.XXXXXX)
        cleanup() {
          ${pkgs.util-linux}/bin/umount "$mnt" 2>/dev/null || true
          ${pkgs.coreutils}/bin/rmdir "$mnt" 2>/dev/null || true
        }
        trap cleanup EXIT
        ${pkgs.util-linux}/bin/mount -t btrfs -o subvolid=5,${btrfsOptsCsv} ${btrfsDevice} "$mnt"
        if [ -d "$mnt/@tmp-blank" ]; then
          if [ -d "$mnt/@tmp" ]; then
            ${pkgs.btrfs-progs}/bin/btrfs subvolume delete -R "$mnt/@tmp"
          fi
          ${pkgs.btrfs-progs}/bin/btrfs subvolume snapshot "$mnt/@tmp-blank" "$mnt/@tmp"
        fi
      '';
    };
  };
}
