# savesync

Transactional, Steam-Cloud-style save synchronization for games Steam Cloud
does not manage (or manages poorly, such as Oblivion's `.obse` co-saves).

## Architecture

- **Server (`savesync-server`):** Content-addressed HTTP snapshot server backed
  by SQLite + immutable SHA-256 blobs under `/media/data/srv/savesync`,
  authenticated via Tailscale Whois (fail-closed on same tailnet,
  `allowedUsers`, and `allowedNodes`) with anti-DNS-rebinding `Host` checks and
  CSRF header rejection.
- **Client (`savesync`):** Fast Rust CLI + Steam/game launcher wrapper. On
  Linux, `$out/bin/savesync` is a static C shim that preserves Steam's
  `LD_PRELOAD`/`LD_LIBRARY_PATH` verbatim for `%command%` while isolating the
  sync binary and `zenity-helper` from Steam's runtime.
- **Declarative config:** Shared games live in
  `modules/home/savesync/games.nix`. Native Nix games (`openmw`, `soh`,
  `soh-stable`, `soh-ap`, `2ship`, `dusklight`, `dusklight-ap`,
  `zelda64recomp`, `rpcs3`) in `my.games.packages` are auto-wrapped via
  `my.games.wrappers` when `wrap.enable = true` (bypass with
  `SAVESYNC_DISABLE=1`).

## Steam launch options

Disable Steam's built-in **Steam Cloud** in Properties for every Steam game
managed by `savesync` (especially Oblivion, where Steam Cloud overwrites `.ess`
without `.obse`).

- **NixOS workstations (`sirius-lee`, `nixtower`, `nixybingus`):**
  - Oblivion: `savesync run oblivion -- %command%`
  - Dark Souls II SotFS: `savesync run dark-souls-2-sotfs -- %command%`
- **Steam Deck (`deck`):**
  - Oblivion: `/home/deck/.nix-profile/bin/savesync run oblivion -- %command%`
  - Dark Souls II SotFS: `/home/deck/.nix-profile/bin/savesync run dark-souls-2-sotfs -- %command%`
- **OpenMW:** Launch `openmw` directly rather than `openmw-launcher`, which
  detaches to its unwrapped store binary.

## Day-to-day commands

```console
$ savesync doctor                        # verify Tailscale FQDN, server auth, and resolved roots
$ savesync status [game]                 # local dirty state, server head, active leases
$ savesync pull <game>                   # manual pull / conflict resolution
$ savesync push <game> [-m "..."]        # manual push
$ savesync flush                         # push pending offline sessions without launching games
$ savesync log <game>                    # list main and conflict revisions
$ savesync restore <game> <rev_id>       # restore any historical or conflict revision
```

Every overwrite creates a rolling local safety backup under
`~/.local/state/savesync/backups/<game>/` (keeping the last 10).

## Changing include/exclude rules

Snapshots are immutable and embed the `rules_version` and normalized
`include`/`exclude` globs that produced them. Whenever you change a game's
`include`, `exclude`, or `roots` in `modules/home/savesync/games.nix`:

1. Increment `rulesVersion` for that game (keep `include`/`exclude` identical
   across Linux and macOS for cross-OS games).
2. Deploy the updated configuration to your hosts, then run
   `savesync push <game>` to commit a new snapshot under the updated rules
   (local excluded files stay untouched on disk).

If `rulesVersion` is not incremented, both client and server reject syncs with
HTTP `412` and prompt for the next version. Outdated clients fail closed on
pull/push/flush (and offer **Play Offline** in `savesync run`) until updated.
Pulling or running `savesync restore` against an older snapshot skips paths
outside the current rules without downloading or modifying them on disk, and
preserves newly-included local files that the older snapshot did not track.

## Viewing server logs

`savesync-server` logs structured `key=value` events to `journald` with native
syslog priorities (`info` for check-ins, leases, blob upload summaries, commits,
and restores; `warn` for conflicts, lease overrides, and auth/CSRF rejections;
`error` for disk-full, `tailscaled`, or I/O failures). On `hee-ho` (or any
primary host), `wheel` users can inspect logs without `doas`:

```console
$ journalctl -u savesync-server -f                                                     # live sync/check-in tail
$ journalctl -u savesync-server -u savesync-server-gc -u savesync-backup -n 50 --no-pager
$ journalctl -u savesync-server -p warning --since "24h ago"                           # conflicts, overrides, rejections, errors
$ journalctl -u savesync-server -g 'game=oblivion'                                     # filter by game or device=steamdeck
```

To enable `debug` logging (per-blob transfers, 60 s lease heartbeats,
deduplicated conflict re-flushes) temporarily without redeploying:

```console
$ doas systemctl edit --runtime savesync-server   # set [Service] Environment=SAVESYNC_LOG=debug
$ doas systemctl restart savesync-server
```

## Preparing `hee-ho`'s ZFS dataset

On `hee-ho` (the current primary server), create the ZFS dataset with both
`refquota` and `quota` so Sanoid snapshots stay bounded, then deploy
`just deploy hee-ho` (which creates the `savesync` system user/group and enables
`my.savesyncServer` and Sanoid snapshots) and set dataset ownership:

```console
$ doas zfs create -o refquota=100G -o quota=250G data/srv/savesync
$ doas chown savesync:savesync /media/data/srv/savesync
$ doas chmod 0750 /media/data/srv/savesync
```

## Preparing `nixypi`'s external Btrfs SSD

Wipe and format the external USB SSD on `sirius-lee` before attaching it to
`nixypi` (for use as a warm replica or failover primary):

```console
$ nix shell nixpkgs#gptfdisk nixpkgs#btrfs-progs
$ DEV=/dev/disk/by-id/usb-ROG_ESD-S1C_S1D0NT006215-0:0
$ lsblk -o NAME,SIZE,MODEL,TRAN,FSTYPE,LABEL,MOUNTPOINT "$DEV"
$ doas env PATH="$PATH" sh -c 'for p in "$1"-part*; do [ -e "$p" ] && wipefs -a "$p"; done; wipefs -a "$1"' _ "$DEV"
$ doas env PATH="$PATH" sgdisk --zap-all --new=1:0:0 --typecode=1:8300 --change-name=1:DATA "$DEV"
$ doas udevadm settle
$ doas env PATH="$PATH" mkfs.btrfs -f -L DATA "${DEV}-part1"

$ mnt=$(mktemp -d)
$ doas mount -o subvolid=5,compress=zstd,noatime "${DEV}-part1" "$mnt"
$ doas env PATH="$PATH" btrfs filesystem resize -10G "$mnt"
$ doas env PATH="$PATH" btrfs quota enable --simple "$mnt"
$ doas env PATH="$PATH" btrfs subvolume create "$mnt/@snapshots"
$ doas env PATH="$PATH" btrfs subvolume create "$mnt/@srv-savesync"
$ doas env PATH="$PATH" btrfs qgroup limit 100G "$mnt/@srv-savesync"
$ doas env PATH="$PATH" btrfs qgroup show -re "$mnt"
$ doas umount "$mnt" && rmdir "$mnt"
```

`hosts/nixypi/disko.nix` already pins this drive by hardware ID
(`/dev/disk/by-id/usb-ROG_ESD-S1C_S1D0NT006215-0:0-part1`, label `DATA`), so
just attach the SSD to `nixypi` and run `just deploy nixypi` (in either order).
Under Btrfs `squota` (`--simple`), extents retained by snapshots in `@snapshots`
stay charged to the originating subvolume's qgroup until the snapshot is
deleted. In a CoW metadata `ENOSPC` emergency, reclaim the 10 GiB tail with
`doas btrfs filesystem resize max /media/data/srv/savesync`.

## Setting up `hee-ho -> nixypi` replication

1. Prepare `nixypi`'s external Btrfs SSD as above and ensure
   `/media/data/srv/savesync` is mounted.
2. On `hee-ho`, generate a dedicated root-owned replication SSH keypair:
   ```console
   $ doas install -d -m 0700 /persist/config/savesync
   $ doas ssh-keygen -t ed25519 -N "" -C "savesync@hee-ho" -f /persist/config/savesync/replica_ed25519
   $ doas chmod 0400 /persist/config/savesync/replica_ed25519
   $ doas cat /persist/config/savesync/replica_ed25519.pub
   ```
3. In `hosts/nixypi/configuration.nix`, enable `my.savesyncReplica` with
   `hee-ho`'s public key, run `just deploy nixypi` (which creates the `savesync`
   system user and group), and set dataset ownership:
   ```console
   $ doas chown savesync:savesync /media/data/srv/savesync
   $ doas chmod 0750 /media/data/srv/savesync
   ```
4. Read `nixypi`'s host public key (`cat /persist/etc/ssh/ssh_host_ed25519_key.pub`
   on `nixypi`), set `my.savesyncServer.replication = { enable = true; targetHost = "nixypi"; targetHostKey = "..."; };`
   in `hosts/hee-ho/configuration.nix`, and run `just deploy hee-ho`.

When the replica host is powered off, `savesync-backup.service` logs an info
message in the journal and exits `0` cleanly.

## Migrating primary between `hee-ho` and `nixypi`

1. Quiesce `<old-primary>` and run one final replication to `<new-primary>`:
   ```console
   $ ssh <old-primary> 'doas systemctl stop savesync-server.service'
   $ ssh <old-primary> 'doas systemctl start savesync-backup.service && journalctl -u savesync-backup.service -n 20 --no-pager'
   ```
2. Update three files in one commit:
   - `hosts/<old-primary>/configuration.nix`: disable `my.savesyncServer`
     (optionally enable `my.savesyncReplica` to reverse replication).
   - `hosts/<new-primary>/configuration.nix`: disable `my.savesyncReplica` and
     enable `my.savesyncServer` on `/media/data/srv/savesync` with
     `requireMountPoint = "/media/data/srv/savesync"`,
     `allowedHostLabels = ["<new-primary>"]`, and `hotplugMount = false` on
     `hee-ho` (`hotplugMount = true` on `nixypi`).
   - `modules/home/savesync/default.nix`: update `serverHost` default to
     `"<new-primary>"`.
3. Deploy `just deploy <old-primary>` first (prevents split-brain), then
   `just deploy <new-primary>`, then redeploy clients (`just switch`,
   `just deploy-deck`, `just switch-darwin`). Clients verify `repo_id`
   continuity and resume syncing immediately with zero re-uploads or false
   conflicts.

## Trust boundaries

Workstations with `my.virtualization` (libvirt NAT VMs) or Tailscale subnet
routing (`ip_forward = 1`) SNAT forwarded traffic to the host's Tailscale IP.
Do not allow untrusted guest VMs to forward packets onto `tailscale0`.
