# Patches

Rules for fetched (`fetchpatch`) and vendored patches. `checks.patch-urls` in
`flake.nix` enforces rules 1, 2, 3, and 5; rules 1-10 keep fixed numbers because
`patches/nixpkgs/update.py` and `docs/comments.md` reference them by number.

## Template

```nix
# <Imperative one-liner> https://github.com/NixOS/nixpkgs/pull/<N>
(pkgs.fetchpatch {
  name = "<kebab-case-name>.patch";
  url = "https://github.com/<upstream-owner>/<repo>/commit/<sha40>.diff";
  hash = "sha256-...";
})
```

## Rules

1. **Always `pkgs.fetchpatch` (v1), never `fetchpatch2`.**
   `fetchpatch` uses patchutils 0.3.3 and drops git `index` lines; `fetchpatch2`
   (0.4.2) keeps them. GitHub varies abbreviated blob hash lengths as fork
   networks grow, breaking `fetchpatch2` hashes over time.

2. **Always `.diff`, never `.patch`.**
   `fetchpatch` regroups hunks with `lsdiff | sort -u`; in multi-commit `.patch`
   files, a later modification (`a/foo`) sorts before creation (`b/foo`) and
   aborts `patch -p1`. A net `.diff` avoids this and is smaller for ranges; use
   three-dot `<base>...<head>` with `<base>` as the first commit's parent.

3. **No query parameters.**
   Do not pass `?full_index=1` (inert under `fetchpatch` and ignored by GitHub
   on `/compare/`).

4. **Pin immutable 40-character SHAs** in one of two forms:
   - Single commit: `https://github.com/<owner>/<repo>/commit/<sha40>.diff`
   - Range: `https://github.com/<owner>/<repo>/compare/<base-sha40>...<head-sha40>.diff`

5. **Never `https://github.com/<owner>/<repo>/pull/<N>.diff`.**
   PR URLs follow rebases and force-pushes; resolve to commit SHAs.

6. **Address the upstream root repo, not a fork.**
   GitHub serves fork commits from the shared object store, so root-repo URLs
   survive fork deletion or renames. Put the fork or PR link in the comment.

7. **Set `name` in kebab-case ending in `.patch`** (even for `.diff` URLs) to
   match vendored `.patch` files. `name` only affects the store path.

8. **Comment non-obvious entries above the fetcher:**
   `# <Imperative one-liner> <upstream PR/issue URL>`, or
   `# TODO(<name>) <why>` when no upstream PR exists yet. Self-explanatory
   permanent personal tweaks need no comment.

9. **Vendor patches** when a patch includes renames, mode changes, or binary
   hunks (silently dropped by `fetchpatch`), is hand-edited, or lacks an
   immutable forge URL. Place repo-package patches beside `package.nix` under
   `pkgs/<pkg>/`, and nixpkgs-override patches (for `overlays/` and `modules/`)
   under `patches/<pkg>/<name>.patch`.

10. **Drop patches once they land upstream or in `nixos-unstable`** in a
    `<scope>: drop <what> patch` commit (e.g., `nixpkgs: drop <pkg> patch`).

## The nixpkgs patch set

`patches/nixpkgs/default.nix` declares patches applied directly to `nixpkgs`
(so module, `lib`, and flake patches take effect at eval time).
`patches/nixpkgs/update.py` replays them onto `nixos-unstable`, pushes the
result to the configured fork branch (which `flake.nix` locks),
and records resolved revisions in `patches/nixpkgs/pins.json`. Empty patch sets
are valid (rule 10).

Fixed pins follow rule 4, every entry follows rule 8, and the updater enforces
rule 10. Fork sources and git metadata (renames/modes/binaries) are supported;
hand-edited patches go in `file` entries.

### Entry kinds

Each non-`file` entry takes an optional `from = "<owner>/<repo>"` (default:
channel repo); entries replay in list order (ranges and tracked spans replay
non-merge commits in reverse topological order):

| Entry                                            | Replayed as                                   |
| ------------------------------------------------ | --------------------------------------------- |
| `commit = "<sha40>";`                            | Single commit                                 |
| `range = {base = "<sha40>"; head = "<sha40>";};` | Non-merge commits in `base..head`             |
| `pr = <N>;`                                      | PR's current base-to-head span                |
| `branch = "<name>"; against = "<ref>";`          | Commits since merge base with `<ref>`         |
| `file = ./<name>.patch;`                         | `git am --3way <file>`                        |

Tracked `pr`/`branch` spans follow force-pushes and record stable fork-point
spans in `pins.json`. If a tracked ref vanishes, a PR's synthetic merge ref
disappears (on merge, close, or conflict), or a tracked branch merges into its
comparison ref before reaching `nixos-unstable`, the updater reuses the
recorded span or recovers the pre-merge base via the GitHub PR API and merge
history (falling back to upstream if needed; vendor as `file` if neither serves
the commits).

### Commands and retention

```console
$ just update-nixpkgs --dry-run # resolve and replay locally without pushing
$ just update-nixpkgs           # replay patches onto nixos-unstable and push
$ just update                   # runs update-nixpkgs, flake update --refresh, and package updates
$ SKIP_NIXPKGS=1 just update    # skip nixpkgs branch replay
$ just prune-nixpkgs-pins --dry-run
$ just prune-nixpkgs-pins       # keep newest NIXOS_CONFIG_PIN_KEEP (default: 30) tags
```

- Object cache lives in `~/.cache/nixos-config/nixpkgs` (override via
  `NIXOS_CONFIG_NIXPKGS_CACHE`) and is disposable. On replay conflicts, the
  temporary worktree is preserved with a cleanup command printed.
- Pushes skip no-op tree replays and tag each push as
  `refs/tags/<branch>/pin-<sha40>` so older `flake.lock` revisions stay
  fetchable across force-pushes.
