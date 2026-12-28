# AGENTS.md

Repository conventions and operational runbooks live in `docs/`. Read the
relevant doc before changing anything it covers.

- `docs/commit-style.md`: commit subject scopes, body rules, and `Assisted-by:`
  trailers.
- `docs/comments.md`: when a comment earns its place, prose register, and where
  rationale belongs.
- `docs/package-layout.md`: `$out` layout, attr/pname naming, and stripping or
  signing rules for `pkgs/`.
- `docs/desktop-entries.md`: `makeDesktopItem` and `xdg.desktopEntries` fields
  per the freedesktop `.desktop` spec.
- `docs/patches.md`: fetching, vendoring, and replaying patches (including
  `checks.patch-urls` rules).
- `docs/steam-deck.md`: building, deploying, and troubleshooting the Steam Deck
  Home Manager profile.
- `docs/microvms.md`: adding, migrating, running, and debugging `hee-ho`'s
  microVM servers (referenced by preflight errors).
- `docs/netboot.md`: staging the recovery image, toggling `raspberrypi`'s
  netboot server, and rescuing `hee-ho`.
- `docs/savesync.md`: operating `savesync`, formatting `nixypi`'s external SSD,
  setting up replication, and migrating primary between hosts.
- `docs/aurora.md`: migrating, configuring, updating, and recovering the Aurora
  Silicon host (`nixybingus`).
- `docs/windows.md`: exporting Helix and Zellij configs for Windows.
