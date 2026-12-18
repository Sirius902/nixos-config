# Windows

A runbook: how the Helix and Zellij configs reach a Windows machine. Nix does
not run there, so the files are generated here and copied over by hand.

`homes/windows` imports the same Helix and Zellij modules as every other home
and layers the Windows differences on top: Zellij starts `pwsh`, and Helix's
`C-g` opens `lazygit` in a blocking Zellij floating pane. Nothing activates
that home; the flake exports its generated files as the `windows-configs`
package.

## Prerequisites

Install Helix, Zellij, lazygit and PowerShell (`pwsh`) natively on Windows.

## Exporting

```console
$ just windows-configs <dest>
```

`<dest>` receives `helix/` and `Zellij/`, as writable copies rather than links
into the store.

## Where the files go

- Helix reads `%AppData%\helix\`: copy `helix/config.toml` and
  `helix/languages.toml` there.
- Zellij reads the config directory that `zellij setup --check` prints (ending
  in `Zellij\config\`): copy `Zellij/config/config.kdl` into it.
