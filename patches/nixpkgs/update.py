#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p python3 gitMinimal nix
"""Replay the nixpkgs patch set and update its fork branch."""

import argparse
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Final


class Die(Exception):
    pass


class Paused(Die):
    pass


def git_env() -> dict[str, str]:
    return {**os.environ, "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"}


def commit_env(repo: Path) -> dict[str, str]:
    env = git_env()
    if (
        "GIT_COMMITTER_NAME" not in env
        and git(
            repo,
            "config",
            "--get",
            "user.name",
            capture=True,
            check=False,
            quiet=True,
        ).returncode
        != 0
    ):
        env["GIT_COMMITTER_NAME"] = "nixos-config"
    if (
        "GIT_COMMITTER_EMAIL" not in env
        and git(
            repo,
            "config",
            "--get",
            "user.email",
            capture=True,
            check=False,
            quiet=True,
        ).returncode
        != 0
    ):
        env["GIT_COMMITTER_EMAIL"] = "nixos-config@localhost"
    return env


def run(
    *args: str,
    capture: bool = False,
    capture_stderr: bool = False,
    check: bool = True,
    quiet: bool = False,
    stdin: str | None = None,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    sys.stdout.flush()
    stderr = (
        subprocess.PIPE if capture_stderr else (subprocess.DEVNULL if quiet else None)
    )
    return subprocess.run(
        args,
        check=check,
        text=True,
        input=stdin,
        env=env,
        stdout=subprocess.PIPE if capture else None,
        stderr=stderr,
    )


def run_bytes(
    *args: str,
    capture: bool = False,
    check: bool = True,
    quiet: bool = False,
    stdin: bytes | None = None,
    env: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[bytes]:
    sys.stdout.flush()
    return subprocess.run(
        args,
        check=check,
        input=stdin,
        env=env,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.DEVNULL if quiet else None,
    )


def default_cache() -> Path:
    if override := os.environ.get("NIXOS_CONFIG_NIXPKGS_CACHE"):
        return Path(override)
    xdg = os.environ.get("XDG_CACHE_HOME")
    base = Path(xdg) if xdg and Path(xdg).is_absolute() else Path.home() / ".cache"
    return base / "nixos-config/nixpkgs"


CACHE: Final = default_cache()

EMPTY_TREE: Final = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
SHA40: Final = re.compile(r"[0-9a-f]{40}")
REPO_RE: Final = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
GITHUB_API_VERSION: Final = "2022-11-28"
GITHUB_USER_AGENT: Final = "nixos-config-nixpkgs-updater"
GITHUB_API_TIMEOUT: Final = 15


def git(repo: Path, *args: str, **kwargs: Any) -> subprocess.CompletedProcess[str]:
    kwargs.setdefault("env", git_env())
    return run("git", "-C", str(repo), *args, **kwargs)


def git_bytes(
    repo: Path, *args: str, **kwargs: Any
) -> subprocess.CompletedProcess[bytes]:
    kwargs.setdefault("env", git_env())
    return run_bytes("git", "-C", str(repo), *args, **kwargs)


def has_commit(repo: Path, rev: str) -> bool:
    return (
        git(
            repo,
            "--no-lazy-fetch",
            "cat-file",
            "-e",
            f"{rev}^{{commit}}",
            check=False,
            quiet=True,
        ).returncode
        == 0
    )


def is_ancestor(repo: Path, ancestor: str, descendant: str) -> bool:
    if not has_commit(repo, ancestor) or not has_commit(repo, descendant):
        return False
    result = git(
        repo,
        "merge-base",
        "--is-ancestor",
        ancestor,
        descendant,
        check=False,
        capture_stderr=True,
    )
    if result.returncode == 0:
        return True
    if result.returncode == 1:
        return False
    detail = (result.stderr or "").strip()
    suffix = f": {detail}" if detail else ""
    raise Die(
        f"git merge-base --is-ancestor {ancestor} {descendant} failed "
        f"(exit {result.returncode}){suffix}"
    )


def stable_merge_base(repo: Path, base_ref_rev: str, head_rev: str) -> str:
    result = git(
        repo,
        "merge-base",
        "--all",
        base_ref_rev,
        head_rev,
        capture=True,
        check=False,
        capture_stderr=True,
    )
    if result.returncode != 0:
        detail = (result.stderr or "").strip()
        if result.returncode == 1 and not detail:
            raise Die(f"{head_rev} and {base_ref_rev} have no common merge base")
        suffix = f": {detail}" if detail else ""
        raise Die(
            f"git merge-base --all {base_ref_rev} {head_rev} failed "
            f"(exit {result.returncode}){suffix}"
        )
    bases = result.stdout.split()
    if not bases:
        raise Die(f"{head_rev} and {base_ref_rev} have no common merge base")
    if len(bases) == 1:
        return bases[0]
    return base_ref_rev


def find_merge_base_for_head(repo: Path, head: str, target: str) -> str | None:
    def direct_merge_first_parents(*extra_args: str) -> list[str]:
        result = git(
            repo,
            "rev-list",
            *extra_args,
            "--merges",
            "--ancestry-path",
            "--parents",
            f"{head}..{target}",
            capture=True,
            check=False,
            capture_stderr=True,
        )
        if result.returncode != 0:
            return []
        first_parents: list[str] = []
        for line in result.stdout.splitlines():
            parents = line.split()
            if len(parents) == 3 and parents[2] == head:
                first_parents.append(parents[1])
        return first_parents

    p1s = direct_merge_first_parents("--first-parent")
    if p1s:
        base = stable_merge_base(repo, p1s[-1], head)
        return base if base != head else None

    # Handle PRs merged via an integration branch (e.g., staging -> staging-next -> master)
    # without mis-matching fast-forward merges or pulling unrelated branch history.
    p1s = direct_merge_first_parents()
    if len(p1s) == 1:
        base = stable_merge_base(repo, p1s[0], head)
        return base if base != head else None
    return None


def url(repo: str) -> str:
    return f"https://github.com/{repo}.git"


def qualify_branch(ref: str) -> str:
    return ref if ref.startswith("refs/") else f"refs/heads/{ref}"


def validate_repo(value: Any, label: str) -> str:
    if not isinstance(value, str) or not REPO_RE.fullmatch(value):
        raise Die(f"{label} must be 'owner/repo' (got {value!r})")
    return value


def validate_sha40(value: Any, label: str) -> str:
    if not isinstance(value, str) or not SHA40.fullmatch(value):
        raise Die(f"{label} must be a 40-character commit SHA (got {value!r})")
    return value


@dataclass(frozen=True)
class Commit:
    source: str
    rev: str

    @property
    def label(self) -> str:
        return f"commit {self.rev} from {self.source}"


@dataclass(frozen=True)
class Range:
    source: str
    base: str
    head: str

    @property
    def label(self) -> str:
        return f"range {self.base}..{self.head} from {self.source}"


@dataclass(frozen=True)
class PullRequest:
    source: str
    number: int

    @property
    def key(self) -> str:
        return f"{self.source}:refs/pull/{self.number}/head"

    @property
    def label(self) -> str:
        return f"PR {self.source}#{self.number}"


@dataclass(frozen=True)
class Branch:
    source: str
    ref: str
    against: str

    @property
    def key(self) -> str:
        return f"{self.source}:{self.ref}"

    @property
    def label(self) -> str:
        return f"branch {self.ref.removeprefix('refs/heads/')} from {self.source}"


@dataclass(frozen=True)
class PatchFile:
    path: Path
    repo_root: Path

    @property
    def name(self) -> str:
        return str(
            self.path.relative_to(self.repo_root)
            if self.path.is_relative_to(self.repo_root)
            else self.path
        )

    @property
    def label(self) -> str:
        return f"file {self.name}"


Entry = Commit | Range | PullRequest | Branch | PatchFile
ReplayEntry = Commit | Range | PatchFile

ALLOWED_ENTRY_KEYS: Final[dict[str, set[str]]] = {
    "commit": {"commit", "from"},
    "range": {"range", "from"},
    "pr": {"pr", "from"},
    "branch": {"branch", "against", "from"},
    "file": {"file"},
}


@dataclass(frozen=True)
class Spec:
    spec_file: Path
    upstream: str
    channel: str
    fork: str
    branch: str
    entries: tuple[Entry, ...]


def read_spec(spec_file: Path) -> dict[str, Any]:
    nix = ("nix", "--extra-experimental-features", "nix-command")
    out = run(*nix, "eval", "--file", str(spec_file), "--json", capture=True)
    spec: dict[str, Any] = json.loads(out.stdout)
    return spec


def parse_spec(repo_root: Path, spec_file: Path) -> Spec:
    raw = read_spec(spec_file)
    base_spec = raw.get("base")
    if not isinstance(base_spec, dict):
        raise Die("spec 'base' must be an attrset")
    upstream = validate_repo(
        f"{base_spec.get('owner', '')}/{base_spec.get('repo', '')}", "base owner/repo"
    )
    channel_ref = base_spec.get("ref")
    if not isinstance(channel_ref, str) or not channel_ref:
        raise Die("spec 'base.ref' must be a non-empty string")
    fork = validate_repo(raw.get("fork"), "fork")
    fork_branch = raw.get("branch")
    if not isinstance(fork_branch, str) or not fork_branch:
        raise Die("spec 'branch' must be a non-empty string")

    raw_patches = raw.get("patches")
    if not isinstance(raw_patches, list):
        raise Die("spec 'patches' must be a list")

    entries: list[Entry] = []
    seen_keys: set[str] = set()
    for patch in raw_patches:
        if not isinstance(patch, dict):
            raise Die("each patch entry must be an attrset")
        kinds = ALLOWED_ENTRY_KEYS.keys() & patch.keys()
        if len(kinds) != 1:
            raise Die("each patch entry must have exactly one entry kind")

        kind = kinds.pop()
        extra_keys = set(patch.keys()) - ALLOWED_ENTRY_KEYS[kind]
        if extra_keys:
            joined = ", ".join(sorted(extra_keys))
            raise Die(f"{kind} entry has unsupported key(s): {joined}")

        if kind == "file":
            patch_path = patch["file"]
            if not isinstance(patch_path, str) or not patch_path:
                raise Die("file entry must be a non-empty path")
            entries.append(PatchFile(Path(patch_path), repo_root))
            continue

        source = validate_repo(patch.get("from", upstream), f"{kind} 'from'")
        if kind == "commit":
            rev = validate_sha40(patch["commit"], f"{source} commit")
            entries.append(Commit(source, rev))
        elif kind == "range":
            span = patch["range"]
            if not isinstance(span, dict) or set(span.keys()) != {"base", "head"}:
                raise Die("range entry must have exactly 'base' and 'head'")
            span_base = validate_sha40(span["base"], f"{source} range.base")
            span_head = validate_sha40(span["head"], f"{source} range.head")
            entries.append(Range(source, span_base, span_head))
        elif kind == "pr":
            number = patch["pr"]
            if isinstance(number, bool) or not isinstance(number, int) or number <= 0:
                raise Die(f"pr entry must be a positive integer (got {number!r})")
            pr_entry = PullRequest(source, number)
            if pr_entry.key in seen_keys:
                raise Die(f"duplicate patch entry for {pr_entry.label}")
            seen_keys.add(pr_entry.key)
            entries.append(pr_entry)
        else:
            branch_name = patch["branch"]
            if not isinstance(branch_name, str) or not branch_name:
                raise Die("branch entry must be a non-empty string")
            against_name = patch.get("against")
            if not isinstance(against_name, str) or not against_name:
                raise Die(f"branch {branch_name} has no valid comparison ref")
            branch_entry = Branch(
                source,
                qualify_branch(branch_name),
                qualify_branch(against_name),
            )
            if branch_entry.key in seen_keys:
                raise Die(f"duplicate patch entry for {branch_entry.label}")
            seen_keys.add(branch_entry.key)
            entries.append(branch_entry)

    return Spec(
        spec_file=spec_file,
        upstream=upstream,
        channel=qualify_branch(channel_ref),
        fork=fork,
        branch=fork_branch.removeprefix("refs/heads/"),
        entries=tuple(entries),
    )


def read_pins(pins_file: Path) -> dict[str, Any]:
    if not pins_file.exists():
        return {}
    pins: Any = json.loads(pins_file.read_text(encoding="utf-8"))
    return pins if isinstance(pins, dict) else {}


def recorded_span(pins: dict[str, Any], key: str, source: str) -> Range | None:
    spans = pins.get("spans")
    if not isinstance(spans, dict):
        return None
    raw = spans.get(key)
    if not isinstance(raw, dict):
        return None
    base = raw.get("base")
    head = raw.get("head")
    if (
        not isinstance(base, str)
        or not isinstance(head, str)
        or not SHA40.fullmatch(base)
        or not SHA40.fullmatch(head)
        or base == head
    ):
        return None
    return Range(source, base, head)


MISSING_REPO_MARKERS: Final = (
    "Repository not found",
    "terminal prompts disabled",
    "Authentication failed",
)


def ls_remote(source: str, ref: str, *, allow_missing_repo: bool = False) -> str | None:
    result = subprocess.run(
        ("git", "ls-remote", url(source), ref),
        check=False,
        text=True,
        capture_output=True,
        env=git_env(),
    )
    if result.returncode != 0:
        detail = result.stderr.strip()
        if allow_missing_repo and any(
            marker in detail for marker in MISSING_REPO_MARKERS
        ):
            return None
        suffix = f": {detail}" if detail else ""
        raise Die(f"git ls-remote {source} {ref} failed{suffix}")
    for line in result.stdout.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2 and parts[1] == ref:
            return parts[0]
    return None


def github_pr_metadata(
    source: str, number: int
) -> tuple[dict[str, Any] | None, str | None]:
    api_url = f"https://api.github.com/repos/{source}/pulls/{number}"
    headers = {
        "Accept": "application/vnd.github+json",
        "User-Agent": GITHUB_USER_AGENT,
        "X-GitHub-Api-Version": GITHUB_API_VERSION,
    }
    token = (os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN") or "").strip()
    if token:
        headers["Authorization"] = f"Bearer {token}"

    req = urllib.request.Request(api_url, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=GITHUB_API_TIMEOUT) as response:
            payload: Any = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError as error:
        return None, f"GitHub API HTTP {error.code}"
    except urllib.error.URLError as error:
        return None, f"GitHub API error: {error.reason}"
    except (TimeoutError, OSError, json.JSONDecodeError) as error:
        return None, f"GitHub API error: {error}"

    if not isinstance(payload, dict):
        return None, "GitHub API returned unexpected payload"
    return payload, None


def fetch_rev(
    spec: Spec,
    repo: Path,
    source: str,
    rev: str,
    *,
    prefer_upstream: bool = False,
) -> None:
    if not SHA40.fullmatch(rev):
        raise Die(f"{source}: {rev} is not a full 40-character SHA")
    if has_commit(repo, rev):
        return
    candidates = (spec.upstream, source) if prefer_upstream else (source, spec.upstream)
    errors: list[str] = []
    for candidate in dict.fromkeys(candidates):
        filter_args = ("--filter=tree:0",) if candidate == spec.upstream else ()
        fetch = git(
            repo,
            "fetch",
            "--quiet",
            *filter_args,
            "--no-auto-maintenance",
            "--no-tags",
            "--no-write-fetch-head",
            url(candidate),
            rev,
            check=False,
            capture_stderr=True,
        )
        if fetch.returncode == 0 and has_commit(repo, rev):
            return
        detail = (fetch.stderr or "").strip()
        if detail:
            errors.append(f"{candidate}: {detail}")
    suffix = f" ({'; '.join(errors)})" if errors else ""
    raise Die(
        f"neither {source} nor {spec.upstream} can serve {rev}; "
        f"vendor it as a file entry{suffix}"
    )


def fetch_ref(spec: Spec, repo: Path, source: str, ref: str, rev: str) -> None:
    if has_commit(repo, rev):
        return
    filter_args = ("--filter=tree:0",) if source == spec.upstream else ()
    fetched = git(
        repo,
        "fetch",
        "--quiet",
        *filter_args,
        "--no-auto-maintenance",
        "--no-tags",
        "--no-write-fetch-head",
        url(source),
        ref,
        check=False,
        capture_stderr=True,
    )
    if fetched.returncode != 0:
        detail = (fetched.stderr or "").strip()
        suffix = f": {detail}" if detail else ""
        raise Die(f"could not fetch {source} {ref}{suffix}")
    if not has_commit(repo, rev):
        raise Die(f"{source} {ref} changed while it was being resolved; retry")


def resolve_pr(
    spec: Spec,
    cache: Path,
    entry: PullRequest,
    pins: dict[str, Any],
    channel_base: str,
) -> Range:
    head_ref = f"refs/pull/{entry.number}/head"
    merge_ref = f"refs/pull/{entry.number}/merge"
    head = ls_remote(entry.source, head_ref, allow_missing_repo=True)
    if head is None:
        recorded = recorded_span(pins, entry.key, entry.source)
        if recorded is None:
            raise Die(f"{entry.label} is gone and has no recorded span")
        print(f"  {entry.label} is gone; using its recorded span", file=sys.stderr)
        return recorded

    merge = ls_remote(entry.source, merge_ref, allow_missing_repo=True)
    if merge is not None:
        fetch_ref(spec, cache, entry.source, head_ref, head)
        fetch_ref(spec, cache, entry.source, merge_ref, merge)
        parents = git(
            cache, "rev-list", "--parents", "-n1", merge, capture=True
        ).stdout.split()
        if len(parents) == 3 and parents[2] == head:
            base = stable_merge_base(cache, parents[1], head)
            if base != head:
                return Range(entry.source, base, head)
        print(
            f"  {entry.label} merge ref does not match its head; resolving fallback base",
            file=sys.stderr,
        )

    recorded = recorded_span(pins, entry.key, entry.source)
    if recorded is not None and recorded.head == head:
        print(
            f"  {entry.label} has no usable merge ref; using its recorded span",
            file=sys.stderr,
        )
        return recorded

    fetch_ref(spec, cache, entry.source, head_ref, head)
    pr_data, api_error = github_pr_metadata(entry.source, entry.number)
    target_ref = "refs/heads/master"

    if pr_data is not None:
        pr_base = pr_data.get("base")
        base_sha: str | None = None
        if isinstance(pr_base, dict):
            raw_base_ref = pr_base.get("ref")
            if isinstance(raw_base_ref, str) and raw_base_ref:
                target_ref = qualify_branch(raw_base_ref)
            raw_base_sha = pr_base.get("sha")
            if isinstance(raw_base_sha, str) and SHA40.fullmatch(raw_base_sha):
                base_sha = raw_base_sha

        if pr_data.get("state") == "closed" and pr_data.get("merged") is not True:
            print(f"  {entry.label} is closed without merge", file=sys.stderr)

        if base_sha is not None:
            fetch_rev(spec, cache, entry.source, base_sha, prefer_upstream=True)
            base = stable_merge_base(cache, base_sha, head)
            if base != head:
                print(
                    f"  {entry.label} has no usable merge ref; resolved base via GitHub API",
                    file=sys.stderr,
                )
                return Range(entry.source, base, head)

        if pr_data.get("merged") is True:
            merge_sha = pr_data.get("merge_commit_sha")
            if isinstance(merge_sha, str) and SHA40.fullmatch(merge_sha):
                fetch_rev(spec, cache, entry.source, merge_sha, prefer_upstream=True)
                parents = git(
                    cache, "rev-list", "--parents", "-n1", merge_sha, capture=True
                ).stdout.split()
                if len(parents) == 3 and parents[2] == head:
                    base = stable_merge_base(cache, parents[1], head)
                    if base != head:
                        print(
                            f"  {entry.label} is merged; recovered pre-merge base from merge commit",
                            file=sys.stderr,
                        )
                        return Range(entry.source, base, head)
                elif (
                    len(parents) == 2
                    and merge_sha == head
                    and pr_data.get("commits") == 1
                ):
                    print(
                        f"  {entry.label} is merged; recovered parent of single merged commit",
                        file=sys.stderr,
                    )
                    return Range(entry.source, parents[1], head)

    target_rev = ls_remote(entry.source, target_ref, allow_missing_repo=True)
    if target_rev is not None:
        fetch_ref(spec, cache, entry.source, target_ref, target_rev)
        recovered = find_merge_base_for_head(cache, head, target_rev)
        if recovered is not None:
            print(
                f"  {entry.label} has no usable merge ref; recovered pre-merge base from {target_ref}",
                file=sys.stderr,
            )
            return Range(entry.source, recovered, head)

    if is_ancestor(cache, head, channel_base):
        raise Die(
            f"{entry.label} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )

    suffix = f" ({api_error})" if api_error else ""
    raise Die(
        f"{entry.label} has no usable merge ref; its base cannot be determined{suffix}"
    )


def resolve_branch(
    spec: Spec,
    cache: Path,
    entry: Branch,
    pins: dict[str, Any],
    channel_base: str,
) -> Range:
    head = ls_remote(entry.source, entry.ref, allow_missing_repo=True)
    if head is None:
        recorded = recorded_span(pins, entry.key, entry.source)
        if recorded is None:
            raise Die(f"{entry.label} is gone and has no recorded span")
        print(f"  {entry.label} is gone; using its recorded span", file=sys.stderr)
        return recorded

    against = ls_remote(spec.upstream, entry.against)
    if against is None:
        raise Die(f"{spec.upstream} has no {entry.against}")
    # Fetch upstream's comparison ref first (with --filter=tree:0) so fetching the
    # fork branch negotiates existing commits and avoids pulling intermediate trees.
    fetch_ref(spec, cache, spec.upstream, entry.against, against)
    fetch_ref(spec, cache, entry.source, entry.ref, head)
    base = stable_merge_base(cache, against, head)
    if base != head:
        return Range(entry.source, base, head)

    recorded = recorded_span(pins, entry.key, entry.source)
    if recorded is not None and recorded.head == head:
        print(
            f"  {entry.label} is merged into {entry.against}; using its recorded span",
            file=sys.stderr,
        )
        return recorded

    recovered = find_merge_base_for_head(cache, head, against)
    if recovered is not None:
        print(
            f"  {entry.label} is merged into {entry.against}; recovered pre-merge span",
            file=sys.stderr,
        )
        return Range(entry.source, recovered, head)

    if is_ancestor(cache, head, channel_base):
        raise Die(
            f"{entry.label} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )

    raise Die(
        f"{entry.label} is already merged into {entry.against} with no recoverable "
        f"merge commit or recorded span"
    )


def resolve_entries(
    spec: Spec,
    cache: Path,
    pins: dict[str, Any],
    channel_base: str,
) -> tuple[tuple[ReplayEntry, ...], dict[str, Range]]:
    entries: list[ReplayEntry] = []
    spans: dict[str, Range] = {}
    for entry in spec.entries:
        if isinstance(entry, PullRequest):
            span = resolve_pr(spec, cache, entry, pins, channel_base)
            entries.append(span)
            spans[entry.key] = span
        elif isinstance(entry, Branch):
            span = resolve_branch(spec, cache, entry, pins, channel_base)
            entries.append(span)
            spans[entry.key] = span
        else:
            entries.append(entry)
    return tuple(entries), spans


def diff_patch(repo: Path, *rev_args: str) -> bytes:
    return git_bytes(
        repo,
        "-c",
        "diff.noprefix=false",
        "diff",
        "--binary",
        "--no-ext-diff",
        "--no-color",
        *rev_args,
        capture=True,
    ).stdout


def landed(repo: Path, patch: bytes) -> bool:
    reverse = git_bytes(
        repo,
        "-c",
        "apply.whitespace=nowarn",
        "apply",
        "--reverse",
        "--check",
        "-",
        stdin=patch,
        check=False,
        quiet=True,
    )
    return reverse.returncode == 0


def paused(worktree: Path, what: str, *, cache: Path = CACHE) -> Paused:
    return Paused(
        f"{what} did not apply; the replay is preserved in {worktree}\n"
        f"inspect it there, then remove it with:\n"
        f"git -C {shlex.quote(str(cache))} worktree remove --force "
        f"{shlex.quote(str(worktree))} && rmdir {shlex.quote(str(worktree.parent))}"
    )


def pick(
    spec: Spec,
    repo: Path,
    source: str,
    rev: str,
    *,
    cache: Path = CACHE,
    allow_landed: bool = False,
) -> bool:
    parents = git(
        repo, "rev-list", "--parents", "-n1", rev, capture=True
    ).stdout.split()
    if len(parents) > 2:
        raise Die(f"{source} {rev} is a merge commit; pin non-merge commits instead")
    parent = parents[1] if len(parents) == 2 else EMPTY_TREE
    patch = diff_patch(repo, parent, rev)
    if not patch or landed(repo, patch):
        if allow_landed:
            print(f"  skip {rev} (already in {spec.channel})")
            return False
        raise Die(
            f"{source} {rev} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )
    print(f"  cherry-pick {rev}")
    before = git(repo, "rev-parse", "HEAD", capture=True).stdout.strip()
    result = git(
        repo,
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.hooksPath=/dev/null",
        "cherry-pick",
        "--empty=drop" if allow_landed else "--empty=stop",
        rev,
        check=False,
        env=commit_env(repo),
    )
    if result.returncode == 0:
        after = git(repo, "rev-parse", "HEAD", capture=True).stdout.strip()
        if after == before:
            print(f"  skip {rev} (already in {spec.channel})")
            return False
        return True

    if not allow_landed:
        has_cp_head = (
            git(
                repo,
                "rev-parse",
                "--verify",
                "-q",
                "CHERRY_PICK_HEAD",
                check=False,
                quiet=True,
            ).returncode
            == 0
        )
        unmerged = git(
            repo, "ls-files", "--unmerged", capture=True, check=False
        ).stdout.strip()
        cached = git(
            repo, "diff", "--cached", "--quiet", check=False, quiet=True
        ).returncode
        if has_cp_head and not unmerged and cached == 0:
            git(repo, "cherry-pick", "--abort", check=False, quiet=True)
            raise Die(
                f"{source} {rev} is already in {spec.channel}; drop it from "
                f"{spec.spec_file} (docs/patches.md rule 10)"
            )
    raise paused(repo, f"{source} {rev}", cache=cache)


def pick_span(spec: Spec, repo: Path, span: Range, *, cache: Path = CACHE) -> None:
    listing = git(
        repo,
        "rev-list",
        "--reverse",
        "--topo-order",
        "--no-merges",
        f"{span.base}..{span.head}",
        capture=True,
    )
    revs = listing.stdout.split()
    if not revs:
        raise Die(f"{span.label} adds no commits on top of {span.base}")
    # A later commit can rewrite lines an earlier one added, so only the net
    # diff reverse-applies once the span has landed. Diff from the merge base:
    # a PR's base is its merge ref's first parent, rarely an ancestor of head.
    if len(revs) > 1:
        span_patch = diff_patch(repo, f"{span.base}...{span.head}")
        if landed(repo, span_patch):
            raise Die(
                f"{span.label} is already in {spec.channel}; drop it from "
                f"{spec.spec_file} (docs/patches.md rule 10)"
            )
    picked = False
    for rev in revs:
        if pick(
            spec,
            repo,
            span.source,
            rev,
            cache=cache,
            allow_landed=len(revs) > 1,
        ):
            picked = True
    if not picked:
        raise Die(
            f"{span.label} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )


def apply_file(
    spec: Spec, repo: Path, patch: PatchFile, *, cache: Path = CACHE
) -> None:
    if not patch.path.exists():
        raise Die(f"{patch.name} does not exist")
    if landed(repo, patch.path.read_bytes()):
        raise Die(
            f"{patch.name} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )
    print(f"  am {patch.name}")
    before = git(repo, "rev-parse", "HEAD", capture=True).stdout.strip()
    result = git(
        repo,
        "-c",
        "commit.gpgsign=false",
        "-c",
        "core.hooksPath=/dev/null",
        "am",
        "--3way",
        str(patch.path),
        check=False,
        env=commit_env(repo),
    )
    while result.returncode != 0:
        raw_am_dir = git(
            repo, "rev-parse", "--git-path", "rebase-apply", capture=True
        ).stdout.strip()
        am_dir = Path(raw_am_dir)
        if not am_dir.is_absolute():
            am_dir = repo / am_dir
        unmerged = git(
            repo, "ls-files", "--unmerged", capture=True, check=False
        ).stdout.strip()
        cached = git(
            repo, "diff", "--cached", "--quiet", check=False, quiet=True
        ).returncode
        if (am_dir / "applying").exists() and not unmerged and cached == 0:
            print(f"  skip empty patch in {patch.name} (already in {spec.channel})")
            result = git(
                repo,
                "-c",
                "commit.gpgsign=false",
                "-c",
                "core.hooksPath=/dev/null",
                "am",
                "--skip",
                check=False,
                env=commit_env(repo),
            )
            continue
        raise paused(repo, patch.name, cache=cache)

    after = git(repo, "rev-parse", "HEAD", capture=True).stdout.strip()
    if after == before:
        raise Die(
            f"{patch.name} is already in {spec.channel}; drop it from "
            f"{spec.spec_file} (docs/patches.md rule 10)"
        )


def prepare_cache(spec: Spec, cache: Path = CACHE) -> None:
    if not cache.exists():
        print(f"Cloning {spec.upstream} into {cache} (one time, about 1 GB).")
        run(
            "git",
            "clone",
            "--bare",
            "--filter=tree:0",
            "--single-branch",
            "--branch",
            spec.channel.removeprefix("refs/heads/"),
            url(spec.upstream),
            str(cache),
            env=git_env(),
        )
        return
    if (
        git(
            cache,
            "rev-parse",
            "--git-dir",
            capture=True,
            check=False,
            quiet=True,
        ).returncode
        != 0
    ):
        raise Die(f"{cache} exists but is not a Git repository")
    git(cache, "worktree", "prune", check=False, quiet=True)


def replay(
    spec: Spec,
    repo: Path,
    entries: tuple[ReplayEntry, ...],
    *,
    cache: Path = CACHE,
) -> None:
    for entry in entries:
        print(f"==> {entry.label}")
        if isinstance(entry, Commit):
            fetch_rev(spec, repo, entry.source, entry.rev)
            pick(spec, repo, entry.source, entry.rev, cache=cache)
        elif isinstance(entry, Range):
            fetch_rev(spec, repo, entry.source, entry.base, prefer_upstream=True)
            fetch_rev(spec, repo, entry.source, entry.head)
            pick_span(spec, repo, entry, cache=cache)
        else:
            apply_file(spec, repo, entry, cache=cache)


def fetch_tree(source: str, ref: str, rev: str) -> str:
    with tempfile.TemporaryDirectory(prefix="nixos-config-nixpkgs-tree-") as root:
        repo = Path(root)
        run("git", "init", "--bare", "--quiet", str(repo), env=git_env())
        fetched = git(
            repo,
            "fetch",
            "--quiet",
            "--depth=1",
            "--filter=tree:0",
            "--no-auto-maintenance",
            "--no-tags",
            "--no-write-fetch-head",
            url(source),
            ref,
            check=False,
            capture_stderr=True,
        )
        if fetched.returncode != 0:
            detail = (fetched.stderr or "").strip()
            suffix = f": {detail}" if detail else ""
            raise Die(f"could not fetch {source} {ref}{suffix}")
        if not has_commit(repo, rev):
            raise Die(f"{source} {ref} changed while it was being resolved; retry")
        return git(repo, "log", "-1", "--format=%T", rev, capture=True).stdout.strip()


def push(
    spec: Spec,
    repo: Path,
    *,
    dry_run: bool = False,
    remote_override: str | None = None,
) -> None:
    remote = remote_override or f"git@github.com:{spec.fork}.git"
    branch = f"refs/heads/{spec.branch}"
    remote_head = ls_remote(spec.fork, branch)
    if remote_head is not None:
        remote_tree = fetch_tree(spec.fork, branch, remote_head)
        local_tree = git(repo, "rev-parse", "HEAD^{tree}", capture=True).stdout.strip()
        if remote_tree == local_tree:
            print(
                f"{spec.fork} {spec.branch} already holds this tree; nothing to push."
            )
            return

    pushed = git(repo, "rev-parse", "HEAD", capture=True).stdout.strip()
    pin = f"{spec.branch}/pin-{pushed}"
    if dry_run:
        print(f"--dry-run: would push {pushed} to {spec.fork} {spec.branch} and {pin}.")
        return

    # Annotated tag so prune-pins' %(creatordate) sorts by push time even when
    # the patch set is empty and HEAD is an older upstream commit.
    git(
        repo,
        "-c",
        "tag.gpgSign=false",
        "-c",
        "core.hooksPath=/dev/null",
        "tag",
        "-a",
        "-f",
        "-m",
        f"pin {pushed}",
        pin,
        "HEAD",
        env=commit_env(repo),
    )
    print(f"Pushing {pushed} to {spec.fork} {spec.branch} and {pin}.")
    try:
        git(
            repo,
            "push",
            "--atomic",
            f"--force-with-lease={branch}:{remote_head or ''}",
            remote,
            f"HEAD:{branch}",
            # Force-update the annotated pin tag so re-pushing a previously pinned
            # commit refreshes its tag timestamp instead of aborting --atomic push.
            f"+refs/tags/{pin}:refs/tags/{pin}",
        )
    finally:
        git(repo, "tag", "-d", pin, check=False, quiet=True)


def write_text_atomic(path: Path, content: str) -> None:
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def update(*, dry_run: bool = False, cache: Path = CACHE) -> None:
    repo_root = Path(
        run(
            "git", "rev-parse", "--show-toplevel", capture=True, env=git_env()
        ).stdout.strip()
    )
    spec_file = repo_root / "patches/nixpkgs/default.nix"
    pins_file = repo_root / "patches/nixpkgs/pins.json"

    spec = parse_spec(repo_root, spec_file)
    prepare_cache(spec, cache)
    pins = read_pins(pins_file)

    print(f"Fetching {spec.upstream} {spec.channel}.")
    base = ls_remote(spec.upstream, spec.channel)
    if base is None:
        raise Die(f"{spec.upstream} has no {spec.channel}")
    fetch_rev(spec, cache, spec.upstream, base)
    entries, spans = resolve_entries(spec, cache, pins, base)

    worktree_root = Path(tempfile.mkdtemp(prefix="nixos-config-nixpkgs-"))
    worktree = worktree_root / "worktree"
    try:
        git(cache, "worktree", "add", "--quiet", "--detach", str(worktree), base)
        replay(spec, worktree, entries, cache=cache)
        push(spec, worktree, dry_run=dry_run)
    except Paused:
        raise
    except BaseException:
        if worktree.exists():
            git(
                cache,
                "worktree",
                "remove",
                "--force",
                str(worktree),
                check=False,
                quiet=True,
            )
        if worktree_root.exists():
            shutil.rmtree(worktree_root, ignore_errors=True)
            git(cache, "worktree", "prune", check=False, quiet=True)
        raise
    else:
        git(cache, "worktree", "remove", "--force", str(worktree))
        worktree_root.rmdir()

    serialized_spans = {
        key: {"base": span.base, "head": span.head} for key, span in spans.items()
    }
    output = json.dumps(
        {"base": base, "spans": serialized_spans}, indent=2, sort_keys=True
    )
    if dry_run:
        print(f"--dry-run: would write {pins_file.relative_to(repo_root)}:")
        print(output)
        return
    write_text_atomic(pins_file, f"{output}\n")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="resolve and replay patches locally without pushing or writing pins.json",
    )
    args = parser.parse_args()

    if os.environ.get("SKIP_NIXPKGS") not in (None, "", "0"):
        print("SKIP_NIXPKGS is set; leaving the nixpkgs fork branch alone.")
        return

    try:
        update(dry_run=args.dry_run)
    except Die as error:
        sys.exit(f"error: {error}")
    except subprocess.CalledProcessError as error:
        sys.exit(f"error: {shlex.join(error.cmd)} exited {error.returncode}")


if __name__ == "__main__":
    main()
