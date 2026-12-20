# Package output layout

How to lay out `$out` in derivations under `pkgs/` so packages can coexist in
a profile.

## Why this matters

Profiles (home-manager's `buildEnv`, `nix profile`, `environment.systemPackages`)
merge every installed package's whole `$out` into one symlink tree. Two packages
shipping the same relative path is a conflict: home-manager fails the build,
while the NixOS system profile sets `ignoreCollisions = true` and silently
shadows one of the files.

A derivation with loose files in `bin/` or `lib/` works fine on its own; the
flaw only surfaces when a second package ships the same names. That is why it
tends to land all at once, when a set of related forks first shares a profile.

## Rules

The top level of `$out` is shared namespace. Nothing goes there except the
standard prefixes, and nothing loose goes inside them:

- `bin/` — executables only, uniquely named. Symlinks or wrapper scripts into
  the package's private directory are fine.
- `lib/` — top level is only for libraries other packages link against.
  Anything app-private — dlopen'd plugin modules, mod `.so` trees, bundled
  runtimes — goes in `lib/${pname}/`.
- `share/${pname}/` — the package's private data and self-contained app dirs
  (see below). The merge-designed freedesktop trees keep their usual layout:
  `share/applications`, `share/icons/hicolor`, `share/man`,
  `share/licenses/${pname}`, `share/pixmaps`, `share/metainfo`, `share/doc`.
- A tree a host application owns keeps that application's layout, not ours:
  `lib/udev/rules.d`, `lib/ghidra/Extensions`,
  `share/nautilus-python/extensions`.
- Never invent top-level directories (`$out/valve`, `$out/2s2h`).

Vendored build detritus (dependency headers, static libs — e.g. StormLib's
`include/` + `lib/` leaking from a cmake install) is deleted in `postInstall`,
not relocated.

## Attr names and pname

The attr in `pkgs/all-packages.nix` and the derivation's `pname` may differ,
and the attr's suffix says which kind of variant it is: `_suffix` selects a
version channel of the same product (`shipwright_stable`, `ffmpeg_8`,
`linux_testing`) or a plain fork of it, named for the fork and appended to
the attr it forks (`kytyps5_chenxiao`, `kytyps5-qtlauncher_chenxiao`), while
`-suffix` names a different edition (`shipwright-ap`, `nodejs-slim`).

nixpkgs never carries a *variant* `_` suffix into pname — `ffmpeg_8` is pname
`ffmpeg`, `qemu_full` is pname `qemu` — because those pins are never
co-installed. (An underscore the upstream name itself has stays, which is why
plenty of nixpkgs pnames contain one.) Ours are co-installed: `shipwright` and
`shipwright_stable` share a profile, so `shipwright_stable` keeps
`pname = "shipwright-stable"` to hold the `${pname}` uniqueness invariant
above. nixpkgs does the same wherever a channel variant *is* co-installable,
just indirected — `firefox-esr` keeps a bare pname but reintroduces a
per-variant name for every user-visible path through `nameSuffix`.
`linkerd_stable` → pname `linkerd-stable` and `qemu_kvm` → pname
`qemu-host-cpu-only` are the direct precedents for renaming the pname instead.

An attr diverging from its pname is therefore the convention, not a defect.
Do not "fix" `shipwright_stable` toward `pname = "shipwright"`; that
reintroduces the collisions this document exists to prevent.

## Deciding where a file goes

| What                                                    | Where                                         |
| ------------------------------------------------------- | --------------------------------------------- |
| executable users run                                     | `bin/` (symlink into the app dir is fine)     |
| self-contained app dir (binary + assets kept adjacent)   | `share/${pname}/`, binary symlinked to `bin/` |
| arch-dependent private modules (dlopen'd `.so`, mod dlls) | `lib/${pname}/`                               |
| arch-independent private data                            | `share/${pname}/`                             |
| vendored dependency headers / static libs                | nowhere — delete in `postInstall`             |

Strict FHS would put the binary of an app dir under `libexec/`, but these ports
require assets adjacent to the executable, and nixpkgs' own precedents for this
package family (`sm64coopdx`, `starship-sf64`) use a whole app dir under
`share/${pname}/`. Matching that convention keeps our expressions upstreamable.

## Making the binary find its files

- Ports using `SDL_GetBasePath()` (or anything `/proc/self/exe`-based) resolve
  through symlinks to the real binary, so `bin/foo -> ../share/${pname}/foo` is
  transparent — the game finds assets next to the real file (soh, 2s2h,
  dusklight).
- Wrappers referencing absolute store paths (`makeWrapper`, `wrapProgram
  --run`) just point into the namespaced dir (wwrando, wrye-bash).
- CWD-relative apps get `makeWrapper --chdir $out/share/${pname}` (nixpkgs
  `sm64coopdx`, `zelda64recomp`).
- Apps that *write* to their working directory instead get a wrapper that
  `cd`s into `''${XDG_DATA_HOME:-$HOME/.local/share}/<name>` and refreshes
  symlinks to the shipped store content on every launch — never copy the
  store content in, or it goes stale on updates. User-created files stay
  real files (wwrando; nixpkgs `starship-sf64`).
- Engine/plugin search paths go through env vars in the wrapper
  (`XASH3D_RODIR`, `LD_LIBRARY_PATH` for by-soname dlopen).

## Stripping and signing native code

The strip hook only searches `stripDebugList`, whose default (`bin`, `lib`,
`libexec` and the like) leaves out `share/`. Binaries in an app dir there keep
their debug info, which names the toolchain and source trees they were built
from and so keeps all of those in the runtime closure. Set `stripDebugList` to
the app dir. Where crashes still need debugging, also set
`separateDebugInfo = true`; it copies the debug info into a `debug` output
before the strip runs.

Neither the strip hook nor `darwin.autoSignDarwinBinariesHook` pre-filters
non-binaries in bash: both fork per file across the paths they search. When an
app dir also holds thousands of bundled assets, narrow them off the data tree.
On Darwin, `.app` bundles already separate `Contents/MacOS` from
`Contents/Resources`: set `stripDebugList` to
`["Applications/<App>.app/Contents/MacOS"]` instead of letting an empty list
fall back to all of `Applications/`, and sign executables directly in
`postFixup` with `darwin.signingUtils`'s `sign` (running after strip). On
Linux, executables and `assets/` share `share/${pname}` alongside
`wrapProgram`'s hidden `.foo-wrapped` binary: keep the directory in
`stripDebugList` and exclude asset extensions with basename-glob `stripExclude`
entries (e.g. `["*.yml"]` or `["*.xml"]` — no `/`, because `strip.sh` passes
each pattern to GNU `find -name` as well as `-wholename`).

## Checking a package

```console
$ find $(nix build --no-link --print-out-paths .#foo) -mindepth 1 -maxdepth 2
```

`bin/` should contain only executables; the top levels of `lib/` and `share/`
should contain only namespaced directories and the standard trees (darwin
bundles add `Applications/`). Anything else will collide with some future
package.

`meta.priority` is for genuinely interchangeable tools; it is not a fix for
layout collisions — it only hides them by shadowing one package's files.

## Precedents

- Good: nixpkgs `sm64coopdx` (`share/sm64coopdx` + `--chdir` wrapper),
  `starship-sf64` (`share/starship-sf64`), and the
  `zelda64recomp`/`mariokart64recomp` pair, each under its own `share/${pname}`.
- Bad: nixpkgs `shipwright`, which installs `soh.elf` and its assets straight
  into `lib/` and symlinks `bin/soh` at them, so it collides with any fork.
