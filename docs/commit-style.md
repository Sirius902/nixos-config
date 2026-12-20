# Commit style

One logical unit per commit. Keep the subject concise (aim for <= 72 chars)
with no trailing period.

## Subject

```
<scope>: <imperative summary>
```

- Scope matches the area touched:
  - A package attr exposed by `pkgs/all-packages.nix` or `overlays/`
    (`shipwright_stable:`, `shadps4:`, `_2ship2harkinian:`). Use the exposed
    attr name, not `meta.pname`.
  - A package-family name (`dusklight:`, `kytyps5:`, `hlsdk-portable:`) when
    changing 3+ variants under a shared `pkgs/<family>/` directory whose attrs
    share that prefix.
  - A host under `hosts/` (`hee-ho:`, `sirius-lee:`, `raspberrypi:`, `netboot:`).
  - `home:` for `homes/chris/` and shared `modules/home/`; `deck:` and
    `windows:` for those standalone homes.
  - A module, profile, or service under `modules/` (`desktop:`, `workstation:`,
    `base:`, `gaming:`, `virtualization:`, `microvms:`, `netboot-server:`,
    `zfs:`, `darwin:`, `nixos:`).
  - `nixpkgs:` for entries in `patches/nixpkgs/default.nix`; `patches:` for the
    patch updater scripts themselves.
  - Top-level areas (`flake:`, `lib:`, `overlays:`, `docs:`, `just:`), or
    `treewide:` for sweeps across 4+ unrelated areas.
  - Where a package attr and a module or VM share a name (e.g., `shipwright`,
    `dusklight`, `tes3mp`, `anchor-server`), use the package attr for `pkgs/`
    changes and `home:`, `hee-ho:`, or `microvms:` for config changes.
- Multi-scope subjects:
  - 2-3 coupled variants sharing a prefix may use brace expansion
    (`shadps4{,-qtlauncher}:`, `tes3mp{,-server}:`, `wwrando{,-ap}:`). Always
    include a comma with 2+ real alternatives; never write a lone `foo{-bar}:`.
  - 2-3 distinct scopes use a comma list with no space (`flake,just:`,
    `desktop,home:`).
  - 4+ unrelated scopes belong in separate commits or under `treewide:` (or a
    parent scope such as `pkgs:`, `nixos:`, `overlays:`).
- No conventional-commit type prefixes (`feat(...)`, `fix(...)`, `chore:`).
- Lock updates are `flake: update inputs`; `nix-update` keeps `<attr>: old -> new`.

## Body

No body by default. Write one only when the subject cannot carry the reason,
keeping it to 1-2 sentences. State the reason, never the diff.

Never include:

- System details the repo does not already show.
- Links or references to upstream issues/PRs (URLs, `owner/repo#N`,
  `@mentions`). Put those in source comments so rebases do not re-trigger
  cross-references.
- Diff narration, conversation context ("post-review", "as discussed"), or
  third-person references to the author.

### Bumps that carry a fix

Fold a fix into `<attr>: old -> new` only when `nix-update` itself fails
without it (e.g., a renamed submodule in `postCheckout` prevents prefetching).
If `nix-update` succeeds and the build fails, commit the fix separately.

A folded bump takes one body line stating the cause above `Diff:`/`Changelog:`.
Fixes for `flake: update inputs` fallout land in their own commit directly
after the lock update.

## Trailers

### This repository

Commits, branches, PRs, and vendored patches maintained in this repository
currently adopt nixpkgs' `Assisted-by:` disclosure format, accountability
rules, and exemptions:
https://github.com/NixOS/nixpkgs/blob/master/CONTRIBUTING.md#automationai-policy

- Disclose non-trivial LLM assistance with a single primary trailer naming the
  tool and primary model with its version (for example,
  `Assisted-by: Claude Code (Claude Opus 5.5)` or
  `Assisted-by: Antigravity (Gemini Neon)`).
- Do not use `Co-Authored-By:` or append transient suffixes like `(1M context)`.
- Human-only commits, deterministic automation (`nix-update`, formatters), and
  research/debugging/review that contributes no substantial LLM output to the
  diff take no trailer.
- Unlike nixpkgs' blanket ban on LLM output in prose, human-reviewed
  LLM-assisted edits to docs and comments are permitted here when written in
  plain technical register per `docs/comments.md`.

### Contributions targeting nixpkgs

Anything that targets or applies to nixpkgs (including vendored patches under
`patches/nixpkgs/` and PRs or branches against `NixOS/nixpkgs`) must follow
nixpkgs' full Automation/AI policy, including its prose ban:
https://github.com/NixOS/nixpkgs/blob/master/CONTRIBUTING.md#automationai-policy

### General rules

The Never include rules apply to trailers too (no `Fixes: owner/repo#N`).
