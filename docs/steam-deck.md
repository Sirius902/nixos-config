# Steam Deck

Building, deploying, and troubleshooting the Steam Deck's standalone, rootless
Home Manager generation. Everything builds on the workstation and is pushed over
SSH; nothing builds on the Deck or touches anything outside `/nix/store` and
`$HOME`. The generation owns all of `~/.nix-profile` (including `nix`), so do
not install packages there manually.

## Prerequisites

- `/nix` bind-mounted from `/.steamos/offload/nix` so the store survives SteamOS
  updates (`findmnt /nix`).
- `experimental-features = nix-command` in `~/.config/nix/nix.conf`.

## Steady-state deploy

```console
$ just deploy-deck
```

Override the target host with `DECK_HOST` (default: `steamdeck`; hostname only,
since `deploy-deck` prepends `deck@`). `--substitute-on-destination` pulls
unpatched paths (notably Mesa) from `cache.nixos.org` instead of copying them
over Wi-Fi.

## First activation (fresh Deck or SteamOS reinstall)

Empty `~/.nix-profile` **between** copy and activation (the copy needs
`remote-program` from the existing profile; if interrupted in between, recover
by running `$gen/activate`, which carries its own `nix`):

```console
$ gen=$(just build-deck)
$ nix copy --no-check-sigs --substitute-on-destination \
    --to "ssh://deck@steamdeck?remote-program=~/.nix-profile/bin/nix-store" "$gen"
$ ssh deck@steamdeck '~/.nix-profile/bin/nix profile remove --all'
$ ssh deck@steamdeck "HOME_MANAGER_BACKUP_EXT=hm-bak exec '$gen/activate'"
```

`HOME_MANAGER_BACKUP_EXT` is the standalone equivalent of
`home-manager.backupFileExtension`, preventing `checkLinkTargets` from aborting
on existing regular files.

## Rollback

```console
$ nix-env -p ~/.local/state/nix/profiles/home-manager --list-generations
$ ~/.local/state/nix/profiles/home-manager-<n>-link/activate
```

## Adding games and Steam shortcuts

- Add Deck games to `modules/home/games/base.nix` (or `x86.nix` for x86_64-only
  packages, or a per-game module if mod symlinks are needed; Deck-only packages
  go in `homes/deck/default.nix`) and run `just deploy-deck`. Workstation-only
  games belong in `homes/chris/games.nix`.
- Shortcut fields:
  - **Target:** `/home/deck/.nix-profile/bin/<exe>`
  - **Start In:** `/home/deck/.nix-profile/bin/`
  - **Arguments / Compatibility tool:** none. Relative paths and `~` fail
    `execve` in Game Mode (Play immediately flips back from Stop); setting a
    compatibility tool puts the app inside pressure-vessel where `/nix` does
    not exist.
- List available binaries with `ls ~/.nix-profile/bin`.
- Caveats: Steam overlay and F12 screenshots are disabled on OpenGL titles
  because the wrapper unsets `LD_PRELOAD` (`gameoverlayrenderer.so`). If an app
  copies read-only store files into `$HOME`, run `chmod -R u+w` on that dir.

## User-mode Tailscale

`homes/deck/default.nix` runs rootless `tailscaled` via `systemd --user`
(`--tun=userspace-networking`), exposing a local SOCKS5 proxy at
`127.0.0.1:1055` without touching anything outside `/nix/store` and `$HOME`.
Because there is no root kernel TUN interface, arbitrary games cannot dial
`100.x.y.z` directly; tools that support SOCKS5 (such as `savesync`) and SSH
(`ProxyCommand tailscale nc %h %p`) use it transparently.

One-time enrollment after deploying:

```console
$ systemctl --user status tailscaled
$ tailscale up
$ loginctl enable-linger deck   # optional: keep tailscaled up outside active logins
```

## Troubleshooting launchers

`wrapForSteam` in `overlays/wrappers.nix` wraps Steam-launched GUI apps and
games (via `my.games.wrappers` in `homes/deck/default.nix`, leaving CLI
tools and daemons like `nix`, `tailscale`, and `savesync` unwrapped) and
documents each environment variable. Verify library resolution directly rather
than just checking startup (Mesa/Vulkan drivers can silently fall back):

```console
$ LD_DEBUG=libs ~/.nix-profile/bin/soh 2>&1 | grep libGLX_mesa          # /nix/store/...-mesa-.../lib, never /usr/lib
$ VK_LOADER_DEBUG=all ~/.nix-profile/bin/Zelda64Recompiled 2>&1 | grep -i icd  # single radeon ICD
```
