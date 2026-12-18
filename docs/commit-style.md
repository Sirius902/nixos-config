# Commit style

## Subject

```
<scope>: <imperative summary>
```

- Scope is the thing touched: a package attr (`shipwright:`), a hostname
  (`hee-ho:`), a module area (`minecraft-servers:`, `home:`, `users:`,
  `desktop:`, `workstation:`, `deck:`), a top-level directory (`flake:`,
  `lib:`, `overlays:`, `docs:`, `just:`), `treewide` for a sweep across
  unrelated packages, or a comma list with no space for multi-scope changes
  (`svends,synergyds:`). A package scope is the attr as the flake exposes it,
  not `meta.pname` — `shipwright_stable:`, not `shipwright-stable:`.
- Multi-scope subjects are a comma-separated list of terms, with brace
  expansion inside a term, so `shipwright{,_stable,-ap},_2ship2harkinian:`
  names four attrs. That is how nixpkgs' build queuer reads the prefix — it
  wraps the whole thing in braces and expands once, so a top-level comma and
  a brace group mean the same thing to it. Collapse a term only where it is
  real expansion, two or more alternatives: `shadps4{,-qtlauncher}:`, not
  `shadps4{-qtlauncher}:`, which is a lone alternative and stays literal.
  Expand each term in bash or zsh before committing; every name it prints
  must be an attr the flake exposes, which is `pkgs/all-packages.nix` plus
  everything `overlays/` names — `shadps4:` is a scope on the strength of the
  second. A brace scope won't match `git log --grep=<attr>`; trace a package
  with `git log -- <path>` instead.
- No conventional-commit type prefixes (`feat(…)`, `fix(…)`, `chore:`).
  Nothing in this repo consumes them, the type taxonomy invites judgment
  calls that decay into `chore(`, and the verb already carries that
  information (`hee-ho: work around the I219-V NIC hang`). A sweep across
  unrelated packages is `treewide:`, not `chore:`.
- Lock updates are `flake: update inputs`; `nix-update` commits keep their
  generated `pkg: old -> new` form.

## Body

No body by default. Most commits, including nontrivial ones, are fully
served by the subject line; writing a body is a conscious exception, not
a habit, and stays to a sentence or two when it happens. When one is
warranted it carries the reason, never the diff; `docs/comments.md` holds
the same bar for comments.

Never include:

- Anything about the system that the repo doesn't already show — the
  message describes the change, not the setup.
- Links or references to upstream projects and issues (URLs, `owner/repo#N`,
  `@mentions`) — those live in source comments only, since rebases and
  force-pushes re-trigger cross-references.
- Narration of the diff, conversation context ("post-review", "as
  discussed"), or references to the author in the third person.

### Bumps that carry a fix

Fold a fix into the `pkg: old -> new` commit only when `nix-update` itself
fails without it — a submodule that `postCheckout` names was renamed or
dropped upstream, say, so the new source never prefetches. When `nix-update`
succeeds and the package then fails to build, the bump stays as generated and
the fix is its own commit.

A folded bump takes one body line naming the cause, above the generated
`Diff:`/`Changelog:` line. Fallout from `flake: update inputs` is not folded
into a package bump — it lands in its own commit directly after the lock
update, since the lock is what broke it.

## Trailers

Do not add `Co-Authored-By:` or other AI attribution trailers to commits,
branches, PRs, or patches in this repo.

The one exception is anything that targets or applies to nixpkgs — including
vendored patches under `patches/nixpkgs/` and PRs or branches against nixpkgs.
Follow nixpkgs' automation/AI policy there, using its `Assisted-by:` trailer
naming the tool and the model with its version (for example,
`Assisted-by: Claude Code (Claude Opus 5.5)`):
https://github.com/NixOS/nixpkgs/blob/master/CONTRIBUTING.md#automationai-policy

The Never include rules apply to trailers too. `Fixes: owner/repo#N` is out
for the same reason its prose form is.
