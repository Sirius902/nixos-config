# Comments

Comments are unchecked by Nix, linters, and builds: a stale comment silently
misleads future readers. Write a comment only when it states a constraint the
code cannot, and keep it true for as long as the code around it survives.

## Rules

1. **No comment by default.** Most hunks need none. Platform gates, obvious
   renames, and standard Nix idioms speak for themselves.
2. **Why, never what.** Do not restate the next line in prose.
3. **Anchor to the constraint, not the implementation.** Name the upstream bug,
   spec rule, or platform limit rather than the current tool or rejected
   alternatives. A comment naming `unzip` rots the day the line calls `7zz`.
4. **One reason, one comment.** Place a single comment where the constraint
   actually bites, not repeated across arguments, `nativeBuildInputs`, and
   build phases.
5. **Tags name their retirement condition.** Use `TODO(<name>)` with the exact
   condition that retires it, `FUTURE(<name>)` for open-ended work, and
   `NOTE(<name>)` for a standing fact that lives as long as the code around it.
6. **Plain technical register.** Write terse engineering notes, not essays.
   Avoid figurative turns of phrase, dramatic framing, appositive chains, and
   multi-sentence paragraphs when 1-2 direct lines suffice.

## Where the reason goes

| Reason                          | Location                                           |
| ------------------------------- | -------------------------------------------------- |
| Why this change, now            | Commit body (if the subject does not carry it)     |
| Why this code must stay as-is   | Source comment on the line that would get "fixed"  |
| Why a vendored patch exists     | The patch's own commit message                     |
| Why a `fetchpatch` entry exists | One-liner above it, per `docs/patches.md` rule 8   |

A vendored `patches = [./foo.patch]` entry takes a comment only when the patch
file is a bare `diff --git` with no commit message. `fetchpatch` entries in
`overlays/` and entries in `patches/nixpkgs/default.nix` take one by default
(except self-explanatory permanent personal tweaks per `docs/patches.md` rule 8).

## Shape to avoid

Bad: a 7-line paragraph above a `7zz` call explaining why `unzip` used to fail.
Good: the `7zz` call on its own, plus one sentence in the commit body (or a
single line naming the upstream archive quirk if someone might "simplify" it
back to `unzip`).
