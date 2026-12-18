HOST := env(
  "HOST",
  `if [ "$(uname -s)" = Darwin ]; then scutil --get LocalHostName; else uname -n; fi`
)

NIX_FLAGS := '--extra-experimental-features "nix-command flakes"'

# Hostname only. `deploy-deck` supplies the `deck@` user itself, so a user@host
# here becomes deck@user@host, and a Host alias in ~/.ssh/config cannot set the
# user either.
DECK_HOST := env("DECK_HOST", "steamdeck")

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
