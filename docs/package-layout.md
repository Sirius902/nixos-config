# Package output layout

How to lay out `$out` in `pkgs/` derivations so packages coexist in profiles
(`home-manager`, `nix profile`, `environment.systemPackages`) without file
collisions or silent shadowing.

## Rules

Top-level `$out` is shared namespace. Use only standard prefixes and keep
package-private files namespaced:

- `bin/`: uniquely named executables (symlinks or wrappers into private dirs
  are fine).
- `lib/`: only shared libraries other packages link against. Put app-private
  modules, mod `.so` trees, and bundled runtimes in `lib/${pname}/`.
- `libexec/${pname}/`: internal executables launched via a wrapper or symlink
  in `bin/` (e.g., `kytyps5-qtlauncher`, `kytyps5_chenxiao`).
- `share/${pname}/`: app-private data and self-contained app dirs. Standard
  mergeable freedesktop trees keep their usual paths (`share/applications`,
  `share/icons/hicolor`, `share/man`, `share/licenses/${pname}`,
  `share/pixmaps`, `share/metainfo`, `share/doc`).
- Host-application extension trees keep the host's layout (`lib/udev/rules.d`,
  `lib/ghidra/Extensions`, `share/nautilus-python/extensions`).
- Never create custom top-level dirs (`$out/valve`, `$out/2s2h`).
- Delete leaked vendored build detritus (e.g., bundled dependency headers and
  static libs) in `postInstall` instead of relocating it.

| File type                                                  | Location                                      |
| ---------------------------------------------------------- | --------------------------------------------- |
| User executable                                            | `bin/` (symlink into app dir is fine)         |
| Internal executable (wrapped or symlinked from `bin/`)     | `libexec/${pname}/`                           |
| Self-contained app dir (binary + adjacent assets)          | `share/${pname}/`, binary symlinked to `bin/` |
| Arch-dependent private modules (dlopen `.so`, mod libs)    | `lib/${pname}/`                               |
| Arch-independent private data                              | `share/${pname}/`                             |
| Vendored dependency headers / static libs                  | Delete in `postInstall`                       |

Putting self-contained game ports under `share/${pname}/` matches nixpkgs
precedents (`sm64coopdx`, `starship-sf64`, `zelda64recomp`) instead of
colliding under `lib/` (as upstream `shipwright` does).

## Attr names and `pname`

- `_suffix` selects a version channel (`shipwright_stable`, `ffmpeg_8`) or a
  fork (`kytyps5_chenxiao`, `kytyps5-qtlauncher_chenxiao`).
- `-suffix` names a distinct edition (`shipwright-ap`, `nodejs-slim`).
- Co-installable variants need distinct `pname`s to keep `${pname}` paths
  disjoint (e.g., `shipwright_stable` keeps `pname = "shipwright-stable"`, like
  nixpkgs' `linkerd_stable` -> `linkerd-stable` and `qemu_kvm` ->
  `qemu-host-cpu-only`). Do not change `shipwright_stable`'s `pname` back to
  `"shipwright"`.

## Helping binaries locate assets

- `SDL_GetBasePath()` / `/proc/self/exe` apps resolve through symlinks:
  `bin/foo -> ../share/${pname}/foo` works directly (`shipwright`,
  `_2ship2harkinian`, `dusklight`).
- Wrapper scripts (`makeWrapper`, `wrapProgram`) pass absolute `$out/...` paths
  (`wwrando`, `wrye-bash`) or env vars (`XASH3D_RODIR`, `LD_LIBRARY_PATH`).
- CWD-relative read-only apps: `makeWrapper --chdir $out/share/${pname}`.
- CWD-writing apps: wrapper `cd`s into
  `''${XDG_DATA_HOME:-$HOME/.local/share}/<name>` and refreshes symlinks to
  store assets on every launch (never copy store content in, or updates go
  stale; user files remain regular files).

## Stripping and signing native code

- `stripDebugList` defaults to `bin`, `lib`, `libexec`, etc., skipping `share/`.
  Add `share/${pname}` so debug info does not retain toolchain/source paths in
  the runtime closure. Set `separateDebugInfo = true` when crash debugging is
  needed.
- Both `strip.sh` and `darwin.autoSignDarwinBinariesHook` fork per file without
  pre-filtering non-binaries, so narrow them off large asset trees:
  - **Darwin `.app` bundles:** set
    `stripDebugList = ["Applications/<App>.app/Contents/MacOS"]` and sign
    executables directly in `postFixup` with `darwin.signingUtils`'s `sign`
    (after strip).
  - **Linux app dirs with bundled assets:** keep `share/${pname}` in
    `stripDebugList` and exclude asset extensions with basename-glob
    `stripExclude` entries (e.g., `["*.yml" "*.xml"]`; no `/` because `strip.sh`
    passes patterns to GNU `find -name` and `-wholename`).

## Checking a package

```console
$ find $(nix build --no-link --print-out-paths .#foo) -mindepth 1 -maxdepth 2
```

`bin/` should hold only executables; `lib/`, `libexec/`, and `share/` top
levels should hold only namespaced dirs and standard trees (plus
`Applications/` on Darwin). Do not use `meta.priority` to hide layout
collisions.
