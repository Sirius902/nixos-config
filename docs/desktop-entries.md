# Desktop entries

Field rules for `makeDesktopItem` (`desktopName`) and Home Manager
`xdg.desktopEntries` (`name`, e.g., `homes/chris/mime.nix`) per the freedesktop
`.desktop` spec.

## `desktopName` / `name` (`Name=`)

Human-readable product name shown in launchers, with a parenthesized variant
suffix for alternate builds:

```nix
desktopName = "Ship of Harkinian";           # base
desktopName = "Ship of Harkinian (Stable)";  # variant
```

## `genericName` (`GenericName=`)

Application category, never the product name. Omit it if the package has no
meaningful category (true for most games):

- Good: `"Multi-Game Randomizer"` (`archipelago`), `"Text Editor"`, `"Terminal"`
- Bad: `"Ship of Harkinian"`, `"2 Ship 2 Harkinian"`
