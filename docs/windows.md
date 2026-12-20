# Windows

Exporting Helix and Zellij configs for Windows. Nix does not run there; files
are generated from `homes/windows` (same Helix/Zellij modules, with Zellij
starting `pwsh`) via the `windows-configs` package and copied by hand.

## Prerequisites

Install Helix, Zellij, and PowerShell (`pwsh`) natively on Windows.

## Export and install

```console
$ just windows-configs <dest>
```

`<dest>` receives writable copies of `helix/` and `Zellij/`:

- **Helix (`%AppData%\helix\`):** copy `helix/config.toml` and
  `helix/languages.toml`.
- **Zellij (`zellij setup --check` config dir, ending in `Zellij\config\`):**
  copy `Zellij/config/config.kdl`.
