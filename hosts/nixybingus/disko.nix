{
  inputs,
  lib,
  pkgs,
  utils,
  ...
}: let
  btrfsDevice = "/dev/mapper/cryptroot";
  btrfsOpts = [
    "compress=zstd:1"
    "noatime"
    "ssd"
    "discard=async"
  ];
  btrfsOptsCsv = lib.concatStringsSep "," btrfsOpts;
  mkSubvol = mountpoint: {
    inherit mountpoint;
    mountOptions = btrfsOpts;
  };
in {
  imports = [inputs.disko.nixosModules.disko];

  disko.checkScripts = true;

  # Keep macOS APFS, iBoot, RecoveryOS, and the Aurora macOS stub untouched by
  # referencing only the three installer-created Linux partitions by GPT
  # partlabel with destroy = false.
  disko.devices = {
    nodev."/" = {
      fsType = "tmpfs";
      mountOptions = ["mode=0755" "size=20%"];
    };

    disk = {
      efi = {
        type = "disk";
        device = "/dev/disk/by-partlabel/nixybingus-efi";
        destroy = false;
        content = {
          type = "filesystem";
          format = "vfat";
          mountpoint = "/boot/efi";
          mountOptions = ["fmask=0077" "dmask=0077"];
        };
      };

      boot = {
        type = "disk";
        device = "/dev/disk/by-partlabel/nixybingus-boot";
        destroy = false;
        content = {
          type = "filesystem";
          format = "ext4";
          mountpoint = "/boot";
        };
      };

      cryptroot = {
        type = "disk";
        device = "/dev/disk/by-partlabel/nixybingus-cryptroot";
        destroy = false;
        content = {
          type = "luks";
          name = "cryptroot";
          # Let cryptsetup prompt natively and try LUKS2 tokens; askPassword
          # also triggers shellcheck SC2030/SC2031 across disko subshells.
          askPassword = false;
          settings = {
            allowDiscards = true;
            bypassWorkqueues = true;
          };
          content = {
            type = "btrfs";
            subvolumes = {
              "@nix" = mkSubvol "/nix";
              "@persist" = mkSubvol "/persist";
              "@tmp" = mkSubvol "/tmp";
              "@var-lib" = mkSubvol "/var/lib";
              "@var-log" = mkSubvol "/var/log";
              "@var-cache" = mkSubvol "/var/cache";
              "@var-tmp" = mkSubvol "/var/tmp";
              "@home-chris" = mkSubvol "/home/chris";
              "@home-chris-cache" = mkSubvol "/home/chris/.cache";
              "@steam" = mkSubvol "/media/steam";
              "@steam-compatdata" = mkSubvol "/media/steam/steamapps/compatdata";
              "@steam-shadercache" = mkSubvol "/media/steam/steamapps/shadercache";
            };
            postCreateHook = ''
              mnt=$(mktemp -d)
              trap 'umount "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true' EXIT
              mount -t btrfs -o subvolid=5 "$device" "$mnt"
              chmod 1777 "$mnt/@tmp" "$mnt/@var-tmp"
              chown 1000:100 "$mnt/@home-chris" "$mnt/@home-chris-cache" \
                "$mnt/@steam" "$mnt/@steam-compatdata" "$mnt/@steam-shadercache"
              chmod 0700 "$mnt/@home-chris"
              mkdir -p "$mnt/@steam/steamapps"
              chown 1000:100 "$mnt/@steam/steamapps"
              for sv in @tmp @var-cache @var-tmp @home-chris-cache @steam-shadercache; do
                if [ ! -e "$mnt/$sv-blank" ]; then
                  btrfs subvolume snapshot -r "$mnt/$sv" "$mnt/$sv-blank"
                fi
              done
            '';
          };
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
  };

  boot.loader.efi.efiSysMountPoint = "/boot/efi";

  # TODO(Sirius902) Drop once upstream aurora-stage2 handles a tmpfs `/` in
  # bootchain.py's NVMe sanity check.
  nixpkgs.overlays = lib.mkAfter [
    (final: prev: {
      aurora-stage2 = prev.aurora-stage2.overrideAttrs (old: {
        patches = (old.patches or []) ++ [../../patches/aurora-stage2/tmpfs-root-sanity-fallback.patch];
        postPatch =
          (old.postPatch or "")
          + ''
            ${final.python3.interpreter} - <<'EOF'
            from pathlib import Path
            src = Path("bootchain.py").read_text()
            needle = (
                "        source = subprocess.check_output(['findmnt', '-nro', 'SOURCE', '--target', '/'], text=True).strip()\n"
                "        devices = subprocess.check_output(['lsblk', '-snro', 'KNAME', source.split('[')[0]], text=True).split()"
            )
            assert needle in src, "upstream bootchain.py changed sanity(); drop tmpfs-root-sanity-fallback.patch if fixed"
            EOF
          '';
      });
    })
  ];

  # GRUB probing other disks or NVMe namespaces can wedge U-Boot; pin its EFI
  # core image to this install's /boot and ESP UUIDs on the startup disk only.
  boot.loader.grub.extraInstallCommands = let
    grubEfi = pkgs.grub2_efi;
  in ''
    boot_uuid=$(${pkgs.util-linux}/bin/findmnt -nro UUID --mountpoint /boot | ${pkgs.coreutils}/bin/tail -n 1)
    efi_uuid=$(${pkgs.util-linux}/bin/findmnt -nro UUID --mountpoint /boot/efi | ${pkgs.coreutils}/bin/tail -n 1)
    [ -n "$boot_uuid" ] && [ -n "$efi_uuid" ] || exit 1
    ${pkgs.python3.interpreter} ${pkgs.aurora-firstboot}/lib/aurora/aurora-harden-grub / --flavor arch \
      --boot-uuid "$boot_uuid" --efi-uuid "$efi_uuid" \
      --grub-mkimage ${grubEfi}/bin/grub-mkimage --grub-modules ${grubEfi}/lib/grub/arm64-efi
  '';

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
