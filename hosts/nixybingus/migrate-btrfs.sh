#!/usr/bin/env bash
set -euo pipefail

# One-time migration from Aurora Installer's bootstrap Btrfs layout (root/home)
# to nixybingus's subvolume + tmpfs impermanence layout. Run as root on the
# freshly installed Aurora NixOS Minimal system before rebooting into nixybingus.
# Pass `--sync-nix` after `nixos-rebuild boot` to pause nix-daemon and CoW-copy
# `/nix` and `/var/lib` into `@nix` and `@var-lib` cleanly before rebooting.

if [ "$(id -u)" -ne 0 ]; then
  echo "error: run as root (e.g. sudo $0)" >&2
  exit 1
fi

mode="${1:-init}"
if [ "$mode" != "init" ] && [ "$mode" != "--sync-nix" ]; then
  echo "usage: $0 [--sync-nix]" >&2
  exit 2
fi

root_src="$(findmnt -no SOURCE /)"
root_dev="${root_src%%\[*}"
root_fs="$(findmnt -no FSTYPE /)"
if [ "$root_fs" != "btrfs" ]; then
  echo "error: expected btrfs root (bootstrap Aurora image), found '$root_fs' on '$root_src'" >&2
  exit 1
fi

boot_dev="$(findmnt -no SOURCE /boot)"
efi_dev="$(findmnt -no SOURCE /boot/efi)"
btrfs_uuid="$(blkid -s UUID -o value "$root_dev")"
boot_uuid="$(blkid -s UUID -o value "$boot_dev")"
efi_uuid="$(blkid -s UUID -o value "$efi_dev")"

for pair in "btrfs:$btrfs_uuid" "boot:$boot_uuid" "efi:$efi_uuid"; do
  if [ -z "${pair#*:}" ]; then
    echo "error: could not determine ${pair%%:*} filesystem UUID" >&2
    exit 1
  fi
done

dm_name=""
case "$root_dev" in
  /dev/mapper/*)
    dm_name="${root_dev#/dev/mapper/}"
    ;;
  /dev/dm-*)
    dm_name="$(dmsetup info -c --noheadings -o name "$root_dev")"
    ;;
esac

luks_uuid=""
if [ -n "$dm_name" ]; then
  luks_backing="$(cryptsetup status "$dm_name" | awk '$1 == "device:" {print $2; exit}')"
  if [ -n "$luks_backing" ]; then
    luks_uuid="$(blkid -s UUID -o value "$luks_backing")"
  fi
fi

if [ -z "$luks_uuid" ]; then
  echo "error: root '$root_dev' is not backed by LUKS2; enable encryption in the Aurora Installer" >&2
  exit 1
fi

mnt="$(mktemp -d /run/nixybingus-btrfs.XXXXXX)"
nix_daemon_stopped=0
cleanup() {
  if [ "$nix_daemon_stopped" -eq 1 ]; then
    systemctl start nix-daemon.socket nix-daemon.service 2>/dev/null || true
  fi
  umount "$mnt" 2>/dev/null || true
  rmdir "$mnt" 2>/dev/null || true
}
trap cleanup EXIT

mount -t btrfs -o subvolid=5 "$root_dev" "$mnt"

# Copy a directory tree on the same filesystem, skipping sockets and excluded
# top-level relative paths so mounted overlays (e.g. /var/lib/aurora/fex/mesa-rootfs)
# or uid-map files never break the migration.
copy_tree() {
  local src="$1"
  local dst="$2"
  shift 2
  local find_args=(-xdev)
  local excl
  for excl in "$@"; do
    find_args+=(-path "$src/$excl" -prune -o)
  done
  find_args+=(-not -type s -print0)

  local rel item target
  while IFS= read -r -d '' item; do
    [ "$item" = "$src" ] && continue
    rel="${item#"$src"/}"
    target="$dst/$rel"
    if [ -d "$item" ] && [ ! -L "$item" ]; then
      mkdir -p "$target"
      chmod --reference="$item" "$target"
      chown --reference="$item" "$target"
    else
      mkdir -p "$(dirname "$target")"
      cp -a --reflink=auto --remove-destination "$item" "$target"
    fi
  done < <(find "$src" "${find_args[@]}")
}

if [ "$mode" = "--sync-nix" ]; then
  if [ ! -d "$mnt/@nix" ] || [ ! -d "$mnt/@var-lib" ]; then
    echo "error: @nix/@var-lib subvolumes not found; run $0 first" >&2
    exit 1
  fi

  echo "Stopping nix-daemon to copy a consistent Nix DB and store..."
  systemctl stop nix-daemon.socket nix-daemon.service
  nix_daemon_stopped=1

  rm -rf "$mnt/@nix/var/nix/db"
  cp -a -x --reflink=always --remove-destination /nix/. "$mnt/@nix/"

  echo "Syncing /var/lib into @var-lib (skipping sockets, cross-mounts, and uid/gid maps)..."
  copy_tree /var/lib "$mnt/@var-lib" "nixos/uid-map" "nixos/gid-map"

  sync
  echo "Synced /nix and /var/lib into @nix and @var-lib. Ready to reboot."
  exit 0
fi

mk_subvol() {
  local name="$1"
  if [ ! -e "$mnt/$name" ]; then
    btrfs subvolume create "$mnt/$name"
  fi
}

mk_blank_snapshot() {
  local src="$1"
  local snap="$2"
  if [ ! -e "$mnt/$snap" ]; then
    btrfs subvolume snapshot -r "$mnt/$src" "$mnt/$snap"
  fi
}

for sv in \
  @nix @persist @tmp \
  @var-lib @var-log @var-cache @var-tmp \
  @home-chris @home-chris-cache \
  @steam @steam-compatdata @steam-shadercache; do
  mk_subvol "$sv"
done

chmod 1777 "$mnt/@tmp" "$mnt/@var-tmp"
chown 1000:100 "$mnt/@home-chris" "$mnt/@home-chris-cache" \
  "$mnt/@steam" "$mnt/@steam-compatdata" "$mnt/@steam-shadercache"
chmod 0700 "$mnt/@home-chris"
mkdir -p "$mnt/@steam/steamapps"
chown 1000:100 "$mnt/@steam/steamapps"

mk_blank_snapshot @tmp @tmp-blank
mk_blank_snapshot @var-cache @var-cache-blank
mk_blank_snapshot @var-tmp @var-tmp-blank
mk_blank_snapshot @home-chris-cache @home-chris-cache-blank
mk_blank_snapshot @steam-shadercache @steam-shadercache-blank

echo "Seeding @var-lib, @var-log, and @persist..."
copy_tree /var/lib "$mnt/@var-lib" "nixos/uid-map" "nixos/gid-map"
copy_tree /var/log "$mnt/@var-log"

mkdir -p "$mnt/@persist/etc/NetworkManager/system-connections" "$mnt/@persist/etc/ssh"
chmod 0700 "$mnt/@persist/etc/NetworkManager/system-connections"

if [ -s /etc/machine-id ] && [ "$(cat /etc/machine-id)" != "uninitialized" ] \
  && [ ! -e "$mnt/@persist/etc/machine-id" ]; then
  cp -a /etc/machine-id "$mnt/@persist/etc/machine-id"
fi
if [ -d /etc/NetworkManager/system-connections ]; then
  cp -a --update=none /etc/NetworkManager/system-connections/. \
    "$mnt/@persist/etc/NetworkManager/system-connections/" 2>/dev/null || true
fi
if [ -d /etc/ssh ]; then
  cp -a --update=none /etc/ssh/ssh_host_* "$mnt/@persist/etc/ssh/" 2>/dev/null || true
fi

host_key="$mnt/@persist/etc/ssh/ssh_host_ed25519_key"
if [ ! -f "$host_key" ]; then
  ssh-keygen -t ed25519 -N "" -f "$host_key" >/dev/null
fi
host_pubkey="$(cat "${host_key}.pub")"

sync

cat <<EOF

Btrfs subvolumes initialized. Paste these UUIDs into hosts/nixybingus/btrfs.nix:

  luksUUID = "$luks_uuid";
  btrfsUUID = "$btrfs_uuid";
  bootUUID = "$boot_uuid";
  efiUUID = "$efi_uuid";

Persisted SSH host ed25519 public key (add its ssh-to-age key to nixos-secrets
for sops password decryption, or SSH in via authorizedKeys after boot):

  $host_pubkey

Next steps:
  1. Update the 4 UUIDs in hosts/nixybingus/btrfs.nix
  2. (Optional) Copy this repo into /home/chris/Dev/nixos on @home-chris so
     aurora.update.flake resolves right after reboot
  3. sudo nixos-rebuild boot --flake .#nixybingus
  4. sudo $0 --sync-nix
  5. sudo reboot
EOF
