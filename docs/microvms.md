# MicroVMs

Running, adding, migrating, and debugging `hee-ho`'s microVM game servers
(`hosts/hee-ho/vms/<name>.nix`, managed by `modules/nixos/microvms`). Preflight
errors point here.

## Day-to-day commands

No `doas` needed:

```console
$ vm list                  # all VMs, states, ports, pending updates
$ vm status <name>         # memory, port-sharing partners, pending update
$ vm start <name>          # stops port-sharing partner first if needed
$ vm stop [-f] <name>      # graceful save & shutdown (-f kills immediately)
$ vm restart <name>        # applies pending config updates
$ vm check <name>          # run preflight checks only
$ vm logs [-f] <name>      # guest console/journal + host helper units
$ vm console <name>        # attach to server console (Ctrl-D detaches)
$ vm shell <name>          # root shell inside guest
```

- `vm start` returns when the guest boots (before the game server finishes
  loading); follow load/steamcmd progress with `vm logs -f <name>`.
- NixOS switches never restart running VMs; `vm list` flags pending updates
  until `vm restart <name>`.
- Players' real source IPs reach the server; local connections from `hee-ho` to
  `127.0.0.1` arrive from `10.0.2.2` (guest gateway).

## Adding a server

1. Declare `hosts/hee-ho/vms/<name>.nix` (use `vms/rl2.nix` as template) and
   import it in `hosts/hee-ho/configuration.nix`:
   - VMs sharing a port stop each other automatically on start.
   - `autostart = true` starts on host boot (default: `false`).
   - `egress = "none"` disables outbound network access.
   - `secrets` maps credential names to host files (see [Secrets](#secrets)).
2. Deploy safely (running VMs stay up; re-login after the first deploy so
   `vm-admin` group membership takes effect):
   ```console
   # From another host:
   $ just deploy hee-ho test
   $ just deploy hee-ho
   # Or locally on hee-ho:
   $ nh os test -H hee-ho .#
   $ just switch
   ```
3. Create the ZFS dataset and chown it to `my.microvms.owner` (`vm start <name>`
   also prints the exact commands if missing):
   ```console
   # Minecraft:
   $ doas zfs create -o mountpoint=/media/data/mc/servers/<name> -o setuid=off \
       -o devices=off -o exec=off -o refquota=250G data/mc/<name>
   # Non-Minecraft (`data/srv` is defined in hosts/hee-ho/disko.nix; on an
   # existing pool without it, create once with:
   #   doas zfs create -o canmount=off -o mountpoint=/media/data/srv \
   #     -o setuid=off -o devices=off -o exec=off data/srv):
   $ doas zfs create -o refquota=250G data/srv/<name>
   $ doas chown "$USER": <path>
   ```
4. Populate data as your user (datasets are idmapped into each guest, so no
   UID/GID adjustments are needed; avoid running `git` inside server
   directories). For a Modrinth Minecraft pack:
   ```console
   $ nix run nixpkgs#mrpack-install -- <slug> <version> --server-dir /media/data/mc/servers/<name>
   ```
   Minecraft servers also need `eula.txt` (`eula=true`), `server.properties`
   with matching `server-port` and `sync-chunk-writes=false`, and a foreground
   `start.sh` (size VM `memory` to JVM heap + ~2-5 GiB depending on modpack
   overhead):
   ```sh
   #!/bin/sh
   cd "$(dirname "$0")"
   exec java -Xmx8G -Xms1G @libraries/net/neoforged/neoforge/<version>/unix_args.txt nogui
   ```
5. Start and watch startup logs: `vm start <name> && vm logs -f <name>`.

## Migrating existing data

- **Plain directory:** `vm start` prints the move-aside, create dataset,
  `rsync -aHAX`, and `chown` steps; delete `.old` after verifying startup.
- **Existing ZFS dataset (stop VM first; `-hR` avoids following symlinks):**
  ```console
  $ doas zfs set mountpoint=<path> setuid=off devices=off exec=off <dataset>
  $ doas chown -hR "$USER": <path>
  ```

## Secrets

`secrets` maps names to host files (e.g., sops secrets), exposed read-only as
root-owned `/run/credstore/<name>` inside the guest (`LoadCredential=<name>`;
see `vms/synergyds.nix`). Secrets load at boot, so run `vm restart <name>` after
rotating one.

## Snapshots and modpack updates

Datasets with `data.snapshots = true` take hourly ZFS snapshots via Sanoid when
dirty (keeping 48 hourly, 14 daily, 4 weekly, 3 monthly; quiescing running
servers such as Minecraft autosave around snapshots).

```console
$ doas zfs list -t snapshot -o name,creation data/mc/<name>
$ ls /media/data/mc/servers/<name>/.zfs/snapshot/<snapshot>/   # recover single file
$ vm stop <name> && doas zfs rollback -r data/mc/<name>@<snapshot>  # destroys newer snapshots
```

Updating a Modrinth modpack:

```console
$ vm stop <name>
$ doas zfs snapshot data/mc/<name>@before-update
$ nix run nixpkgs#mrpack-install -- update --server-dir /media/data/mc/servers/<name>
$ vm start <name>
```

## Removing a server

Stop the VM (`vm stop <name>`), remove `hosts/hee-ho/vms/<name>.nix` and its
import, deploy, then optionally delete data with `doas zfs destroy -r <dataset>`.

## Troubleshooting

- **Preflight failure (`vm start` prints commands):** run the printed commands.
- **Server crash / missing `start.sh` / EULA:** inspect `vm logs <name>`.
- **Host units:** `vm-<name>*` (all shown by `vm logs <name>`).
- **Confinement failures in `vm logs <name>`:**
  - `status=226/NAMESPACE`: missing bind source path.
  - `command not found`: add package to `confinement.packages` in
    `modules/nixos/microvms/host.nix`.
