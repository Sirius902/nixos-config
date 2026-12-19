HOST := env(
  "HOST",
  `if [ "$(uname -s)" = Darwin ]; then scutil --get LocalHostName; else uname -n; fi`
)

NIX_FLAGS := '--extra-experimental-features "nix-command flakes"'

# Hostname only. `deploy-deck` supplies the `deck@` user itself, so a user@host
# here becomes deck@user@host, and a Host alias in ~/.ssh/config cannot set the
# user either.
DECK_HOST := env("DECK_HOST", "steamdeck")

# SSH target for `deploy-netboot` (`host`, `user@host`, or an ~/.ssh/config alias).
PI_HOST := env("PI_HOST", "raspberrypi")

default:
    just --list

fmt:
    nix {{ NIX_FLAGS }} fmt .
    nix {{ NIX_FLAGS }} develop --command ruff format .

check *FLAGS:
    nix {{ NIX_FLAGS }} flake check {{ FLAGS }}

update:
    ./patches/nixpkgs/update.py
    nix {{ NIX_FLAGS }} flake update --refresh
    git diff --quiet flake.lock patches/nixpkgs/pins.json || git commit -m "flake: update inputs" flake.lock patches/nixpkgs/pins.json
    nix {{ NIX_FLAGS }} run ".#update"

update-nixpkgs:
    ./patches/nixpkgs/update.py

prune-nixpkgs-pins *FLAGS:
    ./patches/nixpkgs/prune-pins.py {{ FLAGS }}

switch *FLAGS:
    nh os switch -H "{{ HOST }}" ".#" {{ FLAGS }}

boot *FLAGS:
    nh os boot -H "{{ HOST }}" ".#" {{ FLAGS }}

switch-darwin *FLAGS:
    nh darwin switch -H "{{ HOST }}" ".#" {{ FLAGS }}

build-raspberrypi *FLAGS:
    nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#nixosConfigurations.raspberrypi.config.system.build.toplevel" {{ FLAGS }}

build-iso *FLAGS:
    nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#nixosConfigurations.iso.config.system.build.isoImage" {{ FLAGS }}

build-netboot *FLAGS:
    nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#nixosConfigurations.netboot.config.system.build.netbootTree" {{ FLAGS }}

[positional-arguments]
deploy-netboot host=PI_HOST:
    #!/usr/bin/env bash
    set -euo pipefail
    tree=$(nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#nixosConfigurations.netboot.config.system.build.netbootTree")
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
    size=$(du -scbL -- "$tree"/bzImage "$tree"/initrd "$tree"/netboot.ipxe "$tree"/revision | tail -n1 | cut -f1)
    tar -chf - -C "$tree" bzImage initrd netboot.ipxe revision \
      | nix {{ NIX_FLAGS }} develop --command pv -s "$size" \
      | ssh "$1" "bash -c '$remote_script' _ '$release'"

build-deck *FLAGS:
    nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#homeConfigurations.deck.activationPackage" {{ FLAGS }}

[positional-arguments]
deploy-deck host=DECK_HOST:
    #!/usr/bin/env bash
    set -euo pipefail
    gen=$(nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#homeConfigurations.deck.activationPackage")
    nix {{ NIX_FLAGS }} copy --no-check-sigs --substitute-on-destination \
        --to "ssh://deck@$1?remote-program=~/.nix-profile/bin/nix-store" "$gen"
    ssh "deck@$1" "exec '$gen/activate'"

[positional-arguments]
windows-configs dest:
    #!/usr/bin/env bash
    set -euo pipefail
    out=$(nix {{ NIX_FLAGS }} build --no-link --print-out-paths ".#windows-configs")
    mkdir -p -- "$1"
    cp -Rf -- "$out"/. "$1"
    chmod -R u+w -- "$1/helix" "$1/Zellij"
