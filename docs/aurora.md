# Aurora Silicon (`nixybingus`)

Installing, migrating, updating, and recovering the Apple Silicon NixOS host
`nixybingus`.

## Architecture constraints

- **Shared NVMe:** Apple Silicon Macs keep macOS APFS, iBoot, RecoveryOS, and
  the Aurora macOS Stage 1 stub on the same NVMe disk as Linux. The Aurora
  Installer owns GPT creation for the three Linux partitions; `hosts/nixybingus/disko.nix`
  references them by GPT `PARTLABEL` (`/dev/disk/by-partlabel/nixybingus-{efi,boot,cryptroot}`)
  with `destroy = false` so `disko` never touches the partition table or wipes
  macOS.
- **Separate `nixpkgs` lock:** `inputs.aurora` intentionally does not follow
  `inputs.nixpkgs` so Aurora's kernel, Mesa (Borealis), audio, FEX, and ARM64
  Steam stay binary-cached at `pkgs.aurorasilicon.org/nixos-aurora/cache`.
- **4 KiB userspace (`user4k`):** The host kernel runs 16 KiB pages and uses
  Aurora's `userpages 4k` launcher for Steam and FEX. `modules/nixos/aurora.nix`
  wraps `steam.run` and `steam.run-free` with `userpages 4k` (keeping
  `steam-run` and `me3` in 4 KiB pages without rebuilding Aurora's cached
  `steam` derivation); `programs.steam.protontricks.enable` stays `false`
  because `protontricks` expects x86_64 Proton and `SteamLinuxRuntime_sniper`
  paths.

## Initial cutover from Aurora NixOS Minimal

Install **Aurora NixOS (Minimal)** with LUKS2 enabled via the Aurora Installer,
complete the first-boot setup, update the bootstrap image, and opt into the
speaker stack:

```console
$ sudo aurora-update
$ sudo reboot
$ sudo aurora-speaker-upgrade
```

Clone this repository on the bootstrap system and run the one-time migration
script (cannot run `disko` directly while the bootstrap `subvol=root` is mounted
on `/`):

```console
$ sudo ./hosts/nixybingus/migrate-btrfs.sh
```

This assigns the three GPT `PARTLABEL`s (`nixybingus-{efi,boot,cryptroot}`),
creates all 12 Btrfs subvolumes and 5 read-only `-blank` snapshots matching
`hosts/nixybingus/disko.nix`, seeds `@var-lib`/`@var-log`/`@persist`, and
generates `/persist/etc/ssh/ssh_host_ed25519_key`.

Before rebuilding, onboard the printed SSH host public key as a host-only
recipient in `nixos-secrets` per its `docs/sops.md`, then update the `secrets`
input in this repo (`nix flake update secrets`).

Build the generation, sync a consistent `/nix` store and DB into `@nix`, and
reboot. Because `inputs.secrets` fetches over SSH, forward an SSH agent
(`ssh -A` + `sudo -E`) or pass `--override-input secrets path:<local-copy>` on
the bootstrap image:

```console
$ sudo nixos-rebuild boot --flake .#nixybingus
$ sudo ./hosts/nixybingus/migrate-btrfs.sh --sync-nix
$ sudo reboot
```

Optionally copy the repo into `@home-chris/Dev/nixos` before rebooting so
`aurora.update.flake` (`/home/chris/Dev/nixos#nixybingus`) resolves immediately.

## Post-boot setup

Verify mounts, 4 KiB userpages, and Borealis Vulkan:

```console
$ findmnt -t btrfs,tmpfs,vfat,ext4
$ aurora-diag status
$ getconf PAGESIZE
$ userpages 4k getconf PAGESIZE
$ aurora-fex-vk --check
$ aurora-core-pin --check
```

Enroll Touch ID (works for Noctalia lock screen, `doas`, and polkit; uses one
slot from the Mac's shared 3-slot SEP pool):

```console
$ fprintd-enroll -f right-index-finger chris
```

`nixybingus` keeps plain LUKS2 passphrase unlock by default because passwordless
`aurora-sep-cryptenroll` auto-unlock without enforcing Aurora Secure Boot
(`aurora.secureBoot.securePath = true` + `aurora.sepLuks.bootChain = "require"`)
allows tampering with unencrypted `/boot` to unlock `cryptroot`. Revisit SEP
initrd unlock (`aurora-sep-cryptenroll` + enforcing Secure Boot, or
`aurora-sep-fde` for password + SEP hardware rate-limiting) once upstream
Aurora Secure Boot matures.

Once `nixybingus` is confirmed healthy, reclaim the bootstrap installer's old
`root` and `home` subvolumes:

```console
$ doas sh -c '
    mnt=$(mktemp -d)
    mount -t btrfs -o subvolid=5 /dev/mapper/cryptroot "$mnt"
    btrfs subvolume delete -R "$mnt/root" "$mnt/home"
    umount "$mnt" && rmdir "$mnt"
  '
```

## Steady-state updates and recovery

- **Local rebuild:** `just switch` or `just boot` on `nixybingus`.
- **Remote deploy:** `just deploy nixybingus [switch|boot|test|dry-activate]`
  from another host.
- **Aurora channel updates:** `doas aurora-update` (targets `aurora.update.flake`),
  or `nix flake update aurora` followed by a normal rebuild.
- **Recovery / reinstall:** From an unmounted Linux rescue shell, run `disko`
  against `hosts/nixybingus/disko.nix` (`formatMount` or `destroyFormatMount`;
  all three partitions set `destroy = false`) to open `cryptroot`, ensure all
  subvolumes and `-blank` snapshots exist, and mount under `/mnt`.

## Gaming and FEX notes

- Add `/media/steam` as the default Steam library so games, `compatdata`, and
  `shadercache` land in their dedicated subvolumes.
- Select `Aurora-Proton11-9` for Windows titles (`PROTON_ENABLE_WAYLAND=1` is
  set session-wide; pass `PROTON_ENABLE_WAYLAND=0 %command%` per-game if a title
  needs XWayland). For x86 Linux Steam titles, prefix launch options with
  `aurora-fex-vk %command%`. For older DirectX titles that struggle under
  WineD3D OpenGL, test `WINE_D3D_CONFIG=renderer=vulkan %command%`.
- `DiscordCanary` (`hosts/nixybingus/discord-fex.nix`) runs natively-unpacked
  x86_64 Electron + ARM64 Moonlight under `FEX`. Launch it from a
  terminal first to inspect stderr (try `--no-sandbox` if Chromium's sandbox
  fails under FEX).
