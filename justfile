set shell := ["bash", "-eo", "pipefail", "-c"]
set positional-arguments

HOST := env("HOST", if os() == "macos" { `scutil --get LocalHostName` } else { `uname -n` })

NIX := "nix --extra-experimental-features 'nix-command flakes'"

# Hostname only. `deploy-deck` supplies the `deck@` user itself, so a user@host
# here becomes deck@user@host, and a Host alias in ~/.ssh/config cannot set the
# user either.
DECK_HOST := env("DECK_HOST", "steamdeck")

# SSH target for `deploy raspberrypi` and `deploy-netboot` (`host`, `user@host`,
# or an ~/.ssh/config alias).
PI_HOST := env("PI_HOST", "raspberrypi")

[private]
default:
    @just --list

[group("repo")]
fmt:
    {{ NIX }} fmt .
    {{ NIX }} develop --command ruff format .
    {{ NIX }} develop --command bash -euo pipefail -c 'cargo fmt --manifest-path pkgs/savesync/Cargo.toml --all && cargo fmt --manifest-path pkgs/airpods-battery/Cargo.toml --all'

[group("repo")]
check *FLAGS:
    {{ NIX }} flake check "$@"

[group("repo")]
update: update-nixpkgs
    {{ NIX }} flake update --refresh
    git diff --quiet flake.lock patches/nixpkgs/pins.json || git commit -m "flake: update inputs" flake.lock patches/nixpkgs/pins.json
    {{ NIX }} run ".#update"

[group("repo")]
update-nixpkgs *FLAGS:
    ./patches/nixpkgs/update.py "$@"

[group("repo")]
prune-nixpkgs-pins *FLAGS:
    ./patches/nixpkgs/prune-pins.py "$@"

[group("local")]
switch *FLAGS:
    nh os switch -H {{ quote(HOST) }} ".#" "$@"

[group("local")]
boot *FLAGS:
    nh os boot -H {{ quote(HOST) }} ".#" "$@"

[group("local")]
switch-darwin *FLAGS:
    nh darwin switch -H {{ quote(HOST) }} ".#" "$@"

[group("build")]
build-raspberrypi *FLAGS:
    {{ NIX }} build --no-link --print-out-paths ".#nixosConfigurations.raspberrypi.config.system.build.toplevel" "$@"

[group("build")]
build-iso *FLAGS:
    {{ NIX }} build --no-link --print-out-paths ".#nixosConfigurations.iso.config.system.build.isoImage" "$@"

[group("build")]
build-netboot *FLAGS:
    {{ NIX }} build --no-link --print-out-paths ".#nixosConfigurations.netboot.config.system.build.netbootTree" "$@"

[group("build")]
build-deck *FLAGS:
    {{ NIX }} build --no-link --print-out-paths ".#homeConfigurations.deck.activationPackage" "$@"

[group("build")]
windows-configs dest:
    #!/usr/bin/env bash
    set -euo pipefail
    out=$({{ NIX }} build --no-link --print-out-paths ".#windows-configs")
    mkdir -p -- "$1"
    cp -Rf -- "$out"/. "$1"
    chmod -R u+w -- "$1/helix" "$1/Zellij"

# Deploy a NixOS configuration remotely (`just deploy <host> [switch|boot|test|dry-activate]`).
# Override the SSH target with `TARGET=<ssh-target>` (defaults to `PI_HOST` for
# `raspberrypi`, or `<host>` otherwise).
[group("deploy")]
deploy host *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    host=$1
    shift
    if [ -n "${TARGET:-}" ]; then
      target=$TARGET
    elif [ "$host" = raspberrypi ]; then
      target={{ quote(PI_HOST) }}
    else
      target=$host
    fi
    action=switch
    if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then
      action=$1
      shift
    fi
    case "$action" in
      switch|boot|test|dry-activate) ;;
      *) echo "unknown action: $action (expected switch|boot|test|dry-activate)" >&2; exit 1 ;;
    esac
    remote_host=$(ssh -- "$target" 'uname -n')
    if [ "$remote_host" != "$host" ]; then
      echo "Refusing to deploy '$host' to '$target' (remote uname -n is '$remote_host')" >&2
      exit 1
    fi
    sys=$({{ NIX }} build --no-link --print-out-paths ".#nixosConfigurations.$host.config.system.build.toplevel" ${@+"$@"})
    {{ NIX }} copy --no-check-sigs --substitute-on-destination --to "ssh-ng://$target" "$sys"
    printf -v diff_cmd 'nvd diff /run/current-system %q || true' "$sys"
    ssh -- "$target" "$diff_cmd"
    remote_script='
      set -eu
      expected=$1
      sys=$2
      action=$3
      [ "$(uname -n)" = "$expected" ] || { echo "Refusing to activate on $(uname -n); expected $expected" >&2; exit 1; }
      case "$action" in
        switch|boot) nix-env -p /nix/var/nix/profiles/system --set "$sys" ;;
      esac
      "$sys/bin/switch-to-configuration" "$action"
      if [ -x "$sys/sw/bin/update-firmware" ]; then
        if "$sys/sw/bin/update-firmware" --check; then
          :
        else
          rc=$?
          if [ "$rc" -eq 2 ]; then
            echo "NOTE: /boot/firmware has pending updates; run: doas update-firmware"
          else
            echo "WARNING: firmware check failed (exit $rc)" >&2
          fi
        fi
      fi
    '
    printf -v remote_cmd 'doas sh -c %q _ %q %q %q' "$remote_script" "$host" "$sys" "$action"
    ssh -t -- "$target" "$remote_cmd"

[group("deploy")]
deploy-netboot *FLAGS:
    #!/usr/bin/env bash
    set -euo pipefail
    host={{ quote(PI_HOST) }}
    tree=$({{ NIX }} build --no-link --print-out-paths ".#nixosConfigurations.netboot.config.system.build.netbootTree" ${@+"$@"})
    release="release-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    remote_script='
      set -euo pipefail
      release=$1
      state_dir=/var/lib/netboot
      dest="$state_dir/$release"
      done=0
      cleanup() {
        if [ "$done" -eq 0 ] && [ -e "$dest" ]; then
          chmod -R u+w -- "$dest" 2>/dev/null || true
          rm -rf -- "$dest"
        fi
      }
      trap cleanup EXIT
      mkdir -p -- "$dest"
      chmod 0755 -- "$dest"
      tar --no-same-permissions -xf - -C "$dest"
      chmod 0644 -- "$dest"/*
      ln -sfn -- "$release" "$state_dir/.image.tmp"
      mv -Tf -- "$state_dir/.image.tmp" "$state_dir/image"
      done=1
      for d in "$state_dir"/release-*; do
        if [ "$d" != "$dest" ] && [ -e "$d" ]; then
          chmod -R u+w -- "$d" 2>/dev/null || true
          rm -rf -- "$d"
        fi
      done
      netboot-recovery status
    '
    printf -v remote_cmd 'bash -c %q _ %q' "$remote_script" "$release"
    size=$(du -scbL -- "$tree"/bzImage "$tree"/initrd "$tree"/netboot.ipxe "$tree"/revision | tail -n1 | cut -f1)
    tar -chf - -C "$tree" bzImage initrd netboot.ipxe revision \
      | {{ NIX }} develop --command pv -s "$size" \
      | ssh "$host" "$remote_cmd"

[group("deploy")]
deploy-deck *FLAGS:
    #!/usr/bin/env bash
    set -euo pipefail
    host={{ quote(DECK_HOST) }}
    gen=$({{ NIX }} build --no-link --print-out-paths ".#homeConfigurations.deck.activationPackage" ${@+"$@"})
    {{ NIX }} copy --no-check-sigs --substitute-on-destination \
      --to "ssh://deck@$host?remote-program=~/.nix-profile/bin/nix-store" "$gen"
    printf -v remote_cmd 'exec %q' "$gen/activate"
    ssh "deck@$host" "$remote_cmd"
