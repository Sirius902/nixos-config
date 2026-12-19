# AGENTS.md

Conventions for this repo live in `docs/`. Read the relevant one before
changing anything it covers.

- `docs/commit-style.md` — commit subject scope and summary; when a body is
  warranted, what never belongs in one, and trailers.
- `docs/comments.md` — when a comment earns its place in an expression, and
  where a change's reasoning belongs when it doesn't.
- `docs/package-layout.md` — how to lay out `$out` in `pkgs/` derivations so
  packages coexist in a profile without colliding.
- `docs/desktop-entries.md` — `makeDesktopItem` field usage per the
  freedesktop `.desktop` spec.
- `docs/patches.md` — how patches are fetched and carried, and which of those
  rules `checks.patch-urls` enforces.
- `docs/steam-deck.md` — a runbook: how the Deck's Home Manager generation is
  built, pushed and activated, and what its launchers set and unset.
- `docs/microvms.md` — a runbook: adding, migrating, running and removing
  hee-ho's servers, each in a microVM; every preflight failure points here.
- `docs/netboot.md` — a runbook: staging the recovery image, toggling
  raspberrypi's ProxyDHCP/TFTP/HTTP netboot server, and rescuing hee-ho.
- `docs/windows.md` — a runbook: exporting the Helix and Zellij configs for
  Windows, and where each file goes there.
