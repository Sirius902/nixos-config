#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p python3 gitMinimal nix
"""Delete all but the newest retention tags on the nixpkgs fork."""

import argparse
import json
import os
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any


def git_env() -> dict[str, str]:
    return {**os.environ, "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"}


def run(
    *args: str,
    capture: bool = False,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    sys.stdout.flush()
    return subprocess.run(
        args,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        env=env,
    )


def resolve_input_node(
    nodes: dict[str, Any],
    root_name: str,
    entry: Any,
    *,
    visiting: frozenset[tuple[str, str]] = frozenset(),
) -> str | None:
    if isinstance(entry, str):
        return entry
    if not isinstance(entry, list) or not entry:
        return None
    current_name = root_name
    for step in entry:
        edge = (current_name, str(step))
        if not isinstance(step, str) or edge in visiting:
            return None
        node = nodes.get(current_name)
        if not isinstance(node, dict):
            return None
        inputs = node.get("inputs")
        if not isinstance(inputs, dict):
            return None
        nxt = inputs.get(step)
        resolved = resolve_input_node(nodes, root_name, nxt, visiting=visiting | {edge})
        if resolved is None:
            return None
        current_name = resolved
    return current_name


def locked_nixpkgs_rev(lock_file: Path) -> str | None:
    if not lock_file.exists():
        return None
    lock: dict[str, Any] = json.loads(lock_file.read_text(encoding="utf-8"))
    nodes = lock.get("nodes")
    root_name = lock.get("root", "root")
    if not isinstance(nodes, dict) or not isinstance(root_name, str):
        return None
    root = nodes.get(root_name)
    if not isinstance(root, dict):
        return None
    inputs = root.get("inputs")
    if not isinstance(inputs, dict):
        return None
    nixpkgs_key = resolve_input_node(nodes, root_name, inputs.get("nixpkgs"))
    if nixpkgs_key is None:
        return None
    node = nodes.get(nixpkgs_key)
    if not isinstance(node, dict):
        return None
    locked = node.get("locked")
    if not isinstance(locked, dict):
        return None
    rev = locked.get("rev")
    return rev if isinstance(rev, str) else None


def read_spec(spec_file: Path) -> dict[str, Any]:
    nix = ("nix", "--extra-experimental-features", "nix-command")
    out = run(*nix, "eval", "--file", str(spec_file), "--json", capture=True)
    spec: dict[str, Any] = json.loads(out.stdout)
    return spec


def prune(dry_run: bool) -> None:
    raw_keep = os.environ.get("NIXOS_CONFIG_PIN_KEEP") or "30"
    try:
        keep = int(raw_keep)
    except ValueError:
        sys.exit(f"error: NIXOS_CONFIG_PIN_KEEP must be an integer (got {raw_keep!r})")
    if keep < 1:
        sys.exit("error: NIXOS_CONFIG_PIN_KEEP must be positive")

    repo = Path(
        run(
            "git", "rev-parse", "--show-toplevel", capture=True, env=git_env()
        ).stdout.strip()
    )
    spec = read_spec(repo / "patches/nixpkgs/default.nix")
    fork = spec["fork"]
    branch = spec["branch"].removeprefix("refs/heads/")
    pattern = f"refs/tags/{branch}/pin-*"
    remote_url = f"https://github.com/{fork}.git"

    protected: set[str] = set()
    if lock_rev := locked_nixpkgs_rev(repo / "flake.lock"):
        protected.add(f"refs/tags/{branch}/pin-{lock_rev}")
    branch_ref = f"refs/heads/{branch}"
    ls_out = run(
        "git",
        "ls-remote",
        remote_url,
        branch_ref,
        capture=True,
        env=git_env(),
    ).stdout
    for line in ls_out.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2 and parts[1] == branch_ref:
            protected.add(f"refs/tags/{branch}/pin-{parts[0]}")

    with tempfile.TemporaryDirectory() as tmp:
        git = ("git", "-C", tmp)
        run("git", "init", "--quiet", "--bare", tmp, env=git_env())
        run(
            *git,
            "fetch",
            "--quiet",
            "--no-auto-maintenance",
            "--no-tags",
            "--depth=1",
            "--filter=tree:0",
            remote_url,
            f"+{pattern}:{pattern}",
            env=git_env(),
        )

        refs = run(
            *git,
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname)",
            pattern,
            capture=True,
            env=git_env(),
        ).stdout.split()
        stale = [ref for ref in refs[keep:] if ref not in protected]
        if not stale:
            print(
                f"{fork} has no prunable pin tags (keeping {keep}); nothing to prune."
            )
            return

        for ref in stale:
            print(f"stale: {ref}")
        if dry_run:
            print("--dry-run: nothing deleted.")
            return

        run(
            *git,
            "push",
            "--atomic",
            f"git@github.com:{fork}.git",
            *(f":{ref}" for ref in stale),
            env=git_env(),
        )
        print(f"Deleted {len(stale)} pin tags from {fork}.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dry-run", action="store_true", help="only list the stale tags"
    )
    try:
        prune(**vars(parser.parse_args()))
    except subprocess.CalledProcessError as error:
        sys.exit(f"error: {shlex.join(error.cmd)} exited {error.returncode}")


if __name__ == "__main__":
    main()
