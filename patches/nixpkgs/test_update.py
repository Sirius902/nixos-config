"""Offline unit tests for patches/nixpkgs/update.py and prune-pins.py."""

import importlib.util
import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from patches.nixpkgs import update


def _load_prune_pins() -> Any:
    script = Path(__file__).with_name("prune-pins.py")
    spec = importlib.util.spec_from_file_location("prune_pins", script)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _git_env() -> dict[str, str]:
    return {
        **os.environ,
        "GIT_TERMINAL_PROMPT": "0",
        "LC_ALL": "C",
        "GIT_AUTHOR_NAME": "Test Author",
        "GIT_AUTHOR_EMAIL": "author@example.com",
        "GIT_COMMITTER_NAME": "Test Committer",
        "GIT_COMMITTER_EMAIL": "committer@example.com",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
    }


def _git(repo: Path, *args: str) -> str:
    result = subprocess.run(
        ("git", "-C", str(repo), *args),
        check=True,
        text=True,
        capture_output=True,
        env=_git_env(),
    )
    return result.stdout.strip()


def _init_repo(path: Path, *, bare: bool = False) -> Path:
    cmd = ["git", "init", "-q", "-b", "master"]
    if bare:
        cmd.append("--bare")
    cmd.append(str(path))
    subprocess.run(cmd, check=True, env=_git_env())
    return path


def _commit(repo: Path, files: dict[str, str], message: str) -> str:
    for rel, content in files.items():
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    _git(repo, "add", "-A")
    _git(repo, "-c", "commit.gpgsign=false", "commit", "-q", "-m", message)
    return _git(repo, "rev-parse", "HEAD")


def _make_spec(spec_file: Path, entries: tuple[update.Entry, ...] = ()) -> update.Spec:
    return update.Spec(
        spec_file=spec_file,
        upstream="NixOS/nixpkgs",
        channel="refs/heads/nixos-unstable",
        fork="Sirius902/nixpkgs",
        branch="nixos-config",
        entries=entries,
    )


class SpecValidationTests(unittest.TestCase):
    def _parse(self, raw: dict[str, Any]) -> update.Spec:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spec_file = root / "patches/nixpkgs/default.nix"
            with mock.patch.object(update, "read_spec", return_value=raw):
                return update.parse_spec(root, spec_file)

    def _base_raw(self, patches: list[dict[str, Any]]) -> dict[str, Any]:
        return {
            "base": {"owner": "NixOS", "repo": "nixpkgs", "ref": "nixos-unstable"},
            "fork": "Sirius902/nixpkgs",
            "branch": "nixos-config",
            "patches": patches,
        }

    def test_valid_entries(self) -> None:
        sha_a = "a" * 40
        sha_b = "b" * 40
        spec = self._parse(
            self._base_raw(
                [
                    {"commit": sha_a},
                    {"range": {"base": sha_a, "head": sha_b}},
                    {"pr": 605334},
                    {
                        "branch": "gradle-fix",
                        "against": "master",
                        "from": "Sirius902/nixpkgs",
                    },
                    {"file": "/tmp/example.patch"},
                ]
            )
        )
        self.assertEqual(len(spec.entries), 5)
        self.assertEqual(spec.entries[2], update.PullRequest("NixOS/nixpkgs", 605334))

    def test_rejects_invalid_keys_and_types(self) -> None:
        bad_cases: list[list[dict[str, Any]]] = [
            [{"file": "/tmp/a.patch", "from": "Sirius902/nixpkgs"}],
            [{"pr": 123, "against": "master"}],
            [{"pr": True}],
            [{"pr": 0}],
            [{"pr": "123"}],
            [{"commit": "not-a-sha"}],
            [{"range": {"base": "a" * 40}}],
            [{"pr": 1, "from": "not a repo"}],
            [{"pr": 42}, {"pr": 42}],
            [
                {"branch": "b1", "against": "master", "from": "Sirius902/nixpkgs"},
                {"branch": "b1", "against": "master", "from": "Sirius902/nixpkgs"},
            ],
        ]
        for patches in bad_cases:
            with self.subTest(patches=patches), self.assertRaises(update.Die):
                self._parse(self._base_raw(patches))

    def test_recorded_span_guards_malformed_pins(self) -> None:
        sha_a = "a" * 40
        self.assertIsNone(update.recorded_span({}, "k", "NixOS/nixpkgs"))
        self.assertIsNone(
            update.recorded_span(
                {"spans": {"k": {"base": sha_a, "head": sha_a}}},
                "k",
                "NixOS/nixpkgs",
            )
        )
        self.assertIsNone(
            update.recorded_span(
                {"spans": {"k": {"base": "short", "head": sha_a}}},
                "k",
                "NixOS/nixpkgs",
            )
        )


class ResolutionTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.repo = _init_repo(self.root / "repo")
        self.spec = _make_spec(self.root / "default.nix")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_resolve_pr_uses_stable_merge_base(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "pr")
        pr_head = _commit(self.repo, {"pr.txt": "1\n"}, "pr commit")

        _git(self.repo, "checkout", "-q", "master")
        m1 = _commit(self.repo, {"m.txt": "1\n"}, "master 1")
        _git(self.repo, "checkout", "-q", "--detach", m1)
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            pr_head,
            "-m",
            "merge 1",
        )
        merge1 = _git(self.repo, "rev-parse", "HEAD")

        _git(self.repo, "checkout", "-q", "master")
        m2 = _commit(self.repo, {"m.txt": "2\n"}, "master 2")
        _git(self.repo, "checkout", "-q", "--detach", m2)
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            pr_head,
            "-m",
            "merge 2",
        )
        merge2 = _git(self.repo, "rev-parse", "HEAD")

        entry = update.PullRequest("NixOS/nixpkgs", 605334)
        for merge_rev in (merge1, merge2):
            with (
                mock.patch.object(
                    update,
                    "ls_remote",
                    side_effect=lambda _src, ref, _m=merge_rev, **_kw: (
                        pr_head if ref.endswith("/head") else _m
                    ),
                ),
                mock.patch.object(update, "fetch_ref"),
            ):
                span = update.resolve_pr(self.spec, self.repo, entry, {}, c0)
                self.assertEqual(span, update.Range("NixOS/nixpkgs", c0, pr_head))

    def test_resolve_pr_merged_uses_recorded_span_without_api(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "pr")
        pr_head = _commit(self.repo, {"pr.txt": "1\n"}, "pr commit")

        entry = update.PullRequest("NixOS/nixpkgs", 605334)
        pins = {"spans": {entry.key: {"base": c0, "head": pr_head}}}
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda _src, ref, **_kw: (
                    pr_head if ref.endswith("/head") else None
                ),
            ),
            mock.patch.object(
                update, "github_pr_metadata", side_effect=AssertionError("API called")
            ),
        ):
            span = update.resolve_pr(self.spec, self.repo, entry, pins, c0)
        self.assertEqual(span, update.Range("NixOS/nixpkgs", c0, pr_head))

    def test_resolve_pr_merged_or_conflicting_recovers_via_api_base_sha(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "pr")
        _commit(self.repo, {"pr.txt": "1\n"}, "pr 1")
        pr_head = _commit(self.repo, {"pr.txt": "2\n"}, "pr 2")

        _git(self.repo, "checkout", "-q", "master")
        base_sha = _commit(self.repo, {"a.txt": "conflict\n"}, "master advance")

        entry = update.PullRequest("NixOS/nixpkgs", 605334)
        # Open PR with conflicts (no /merge) and stale speculative merge_commit_sha
        # that must NOT be used because merged=False.
        api_payload = {
            "state": "open",
            "merged": False,
            "merge_commit_sha": "f" * 40,
            "commits": 2,
            "base": {"ref": "master", "sha": base_sha},
            "head": {"sha": pr_head},
        }
        fetch_calls: list[tuple[str, bool]] = []

        def fake_fetch_rev(
            _spec: update.Spec,
            _repo: Path,
            _source: str,
            rev: str,
            *,
            prefer_upstream: bool = False,
        ) -> None:
            fetch_calls.append((rev, prefer_upstream))

        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda _src, ref, **_kw: (
                    pr_head if ref.endswith("/head") else None
                ),
            ),
            mock.patch.object(update, "fetch_ref"),
            mock.patch.object(update, "fetch_rev", side_effect=fake_fetch_rev),
            mock.patch.object(
                update, "github_pr_metadata", return_value=(api_payload, None)
            ),
        ):
            span = update.resolve_pr(self.spec, self.repo, entry, {}, c0)

        self.assertEqual(span, update.Range("NixOS/nixpkgs", c0, pr_head))
        self.assertEqual(fetch_calls, [(base_sha, True)])

    def test_resolve_pr_stale_merge_ref_falls_back_to_api(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "pr")
        old_head = _commit(self.repo, {"pr.txt": "old\n"}, "old pr")
        _git(self.repo, "checkout", "-q", "master")
        m1 = _commit(self.repo, {"m.txt": "1\n"}, "master 1")
        _git(self.repo, "checkout", "-q", "--detach", m1)
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            old_head,
            "-m",
            "stale merge",
        )
        stale_merge = _git(self.repo, "rev-parse", "HEAD")

        _git(self.repo, "checkout", "-q", "-b", "pr-new", c0)
        new_head = _commit(self.repo, {"pr.txt": "new\n"}, "force-pushed pr")

        entry = update.PullRequest("NixOS/nixpkgs", 605334)
        api_payload = {
            "state": "open",
            "merged": False,
            "commits": 1,
            "base": {"ref": "master", "sha": m1},
            "head": {"sha": new_head},
        }
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda _src, ref, **_kw: (
                    new_head if ref.endswith("/head") else stale_merge
                ),
            ),
            mock.patch.object(update, "fetch_ref"),
            mock.patch.object(update, "fetch_rev"),
            mock.patch.object(
                update, "github_pr_metadata", return_value=(api_payload, None)
            ),
        ):
            span = update.resolve_pr(self.spec, self.repo, entry, {}, c0)

        self.assertEqual(span, update.Range("NixOS/nixpkgs", c0, new_head))

    def test_find_merge_base_staging_to_master_and_fast_forward(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "master 0")
        _git(self.repo, "checkout", "-q", "-b", "staging")
        s1 = _commit(self.repo, {"s.txt": "1\n"}, "staging 1")
        s2 = _commit(self.repo, {"s.txt": "2\n"}, "staging 2")

        # PR branches from staging (s2), merges into staging, then staging merges into master.
        _git(self.repo, "checkout", "-q", "-b", "staging-pr", s2)
        pr_head = _commit(self.repo, {"pr.txt": "ok\n"}, "pr on staging")

        _git(self.repo, "checkout", "-q", "staging")
        _commit(self.repo, {"s2.txt": "3\n"}, "staging 3")
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            pr_head,
            "-m",
            "merge pr into staging",
        )
        staging_tip = _git(self.repo, "rev-parse", "HEAD")

        _git(self.repo, "checkout", "-q", "master")
        _commit(self.repo, {"m.txt": "1\n"}, "master 1")
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            staging_tip,
            "-m",
            "merge staging into master",
        )
        master_tip = _git(self.repo, "rev-parse", "HEAD")

        # Must recover s2 (NOT c0, which would replay s1..s2!).
        recovered = update.find_merge_base_for_head(self.repo, pr_head, master_tip)
        self.assertEqual(recovered, s2)
        self.assertNotEqual(recovered, c0)
        self.assertNotEqual(recovered, s1)

        # Fast-forward commit followed by an unrelated merge must NOT return an empty/bogus base.
        _git(self.repo, "checkout", "-q", "master")
        ff_head = _commit(self.repo, {"ff.txt": "1\n"}, "fast-forward commit")
        _git(self.repo, "checkout", "-q", "-b", "other", master_tip)
        other_head = _commit(self.repo, {"other.txt": "1\n"}, "unrelated pr")
        _git(self.repo, "checkout", "-q", "master")
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            other_head,
            "-m",
            "merge other",
        )
        master_after_other = _git(self.repo, "rev-parse", "HEAD")

        self.assertIsNone(
            update.find_merge_base_for_head(self.repo, ff_head, master_after_other)
        )

    def test_resolve_pr_git_fallback_and_rule10_when_api_fails(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "nixos-unstable")
        _git(self.repo, "checkout", "-q", "-b", "pr")
        pr_head = _commit(self.repo, {"pr.txt": "1\n"}, "pr commit")
        _git(self.repo, "checkout", "-q", "master")
        _commit(self.repo, {"m.txt": "1\n"}, "master 1")
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            pr_head,
            "-m",
            "merge pr",
        )
        master_tip = _git(self.repo, "rev-parse", "HEAD")

        entry = update.PullRequest("NixOS/nixpkgs", 605334)
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda _src, ref, **_kw: {
                    "refs/pull/605334/head": pr_head,
                    "refs/pull/605334/merge": None,
                    "refs/heads/master": master_tip,
                }.get(ref),
            ),
            mock.patch.object(update, "fetch_ref"),
            mock.patch.object(
                update, "github_pr_metadata", return_value=(None, "GitHub API HTTP 403")
            ),
        ):
            span = update.resolve_pr(self.spec, self.repo, entry, {}, c0)
        self.assertEqual(span, update.Range("NixOS/nixpkgs", c0, pr_head))

        # When neither merge ref, API, nor target branch finds a merge, but head is
        # already an ancestor of channel_base, raise rule 10.
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda _src, ref, **_kw: (
                    pr_head if ref.endswith("/head") else None
                ),
            ),
            mock.patch.object(update, "fetch_ref"),
            mock.patch.object(
                update, "github_pr_metadata", return_value=(None, "GitHub API HTTP 403")
            ),
            self.assertRaisesRegex(update.Die, "rule 10"),
        ):
            update.resolve_pr(self.spec, self.repo, entry, {}, master_tip)

    def test_resolve_branch_fetch_order_and_post_merge_recovery(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "nixos-unstable")
        _git(self.repo, "checkout", "-q", "-b", "fork-branch")
        br_head = _commit(self.repo, {"br.txt": "1\n"}, "branch commit")
        _git(self.repo, "checkout", "-q", "master")
        m1 = _commit(self.repo, {"m.txt": "1\n"}, "master 1")

        entry = update.Branch(
            "Sirius902/nixpkgs", "refs/heads/fork-branch", "refs/heads/master"
        )
        fetch_order: list[tuple[str, str]] = []

        def fake_fetch_ref(
            _spec: update.Spec, _cache: Path, source: str, ref: str, _rev: str
        ) -> None:
            fetch_order.append((source, ref))

        # Unmerged: upstream against must be fetched BEFORE fork branch.
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda src, _ref, **_kw: (
                    br_head if src == "Sirius902/nixpkgs" else m1
                ),
            ),
            mock.patch.object(update, "fetch_ref", side_effect=fake_fetch_ref),
        ):
            span = update.resolve_branch(self.spec, self.repo, entry, {}, c0)
        self.assertEqual(span, update.Range("Sirius902/nixpkgs", c0, br_head))
        self.assertEqual(
            fetch_order,
            [
                ("NixOS/nixpkgs", "refs/heads/master"),
                ("Sirius902/nixpkgs", "refs/heads/fork-branch"),
            ],
        )

        # Now merge fork-branch into master while nixos-unstable is still at c0.
        _git(
            self.repo,
            "-c",
            "commit.gpgsign=false",
            "merge",
            "--no-ff",
            "-q",
            br_head,
            "-m",
            "merge fork-branch",
        )
        master_merged = _git(self.repo, "rev-parse", "HEAD")

        # Unrecorded post-merge branch recovers pre-merge span instead of dying on empty range.
        with (
            mock.patch.object(
                update,
                "ls_remote",
                side_effect=lambda src, _ref, **_kw: (
                    br_head if src == "Sirius902/nixpkgs" else master_merged
                ),
            ),
            mock.patch.object(update, "fetch_ref"),
        ):
            span = update.resolve_branch(self.spec, self.repo, entry, {}, c0)
        self.assertEqual(span, update.Range("Sirius902/nixpkgs", c0, br_head))

    def test_stable_merge_base_rejects_unrelated_histories(self) -> None:
        c0 = _commit(self.repo, {"a.txt": "0\n"}, "master")
        _git(self.repo, "checkout", "-q", "--orphan", "unrelated")
        _git(self.repo, "rm", "-rfq", ".")
        u0 = _commit(self.repo, {"u.txt": "1\n"}, "orphan")
        with self.assertRaisesRegex(update.Die, "no common merge base"):
            update.stable_merge_base(self.repo, c0, u0)


class ReplayAndPushTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.repo = _init_repo(self.root / "repo")
        self.spec = _make_spec(self.root / "default.nix")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_pick_span_empty_drop_all_commits_raises_rule10(self) -> None:
        base_lines = [f"L{i}" for i in range(1, 14)]
        c0 = _commit(self.repo, {"f.txt": "\n".join(base_lines) + "\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "topic")
        p1 = list(base_lines)
        p1[3] = "P1"
        _commit(self.repo, {"f.txt": "\n".join(p1) + "\n"}, "patch 1")
        p2 = list(p1)
        p2[9] = "P2"
        h = _commit(self.repo, {"f.txt": "\n".join(p2) + "\n"}, "patch 2")

        # On channel, both changes landed PLUS context edits 2 lines away (inside
        # unified diff's 3-line context so `git apply --reverse --check` returns
        # False, yet non-adjacent so 3-way merge cleanly hits --empty=drop).
        _git(self.repo, "checkout", "-q", "master")
        ch = list(p2)
        ch[1] = "SHIFT_TOP"
        ch[11] = "SHIFT_BOT"
        _commit(self.repo, {"f.txt": "\n".join(ch) + "\n"}, "channel")

        span = update.Range("NixOS/nixpkgs", c0, h)
        with self.assertRaisesRegex(update.Die, "rule 10"):
            update.pick_span(self.spec, self.repo, span, cache=self.repo)

    def test_pick_non_conflict_failure_does_not_claim_rule10(self) -> None:
        c0 = _commit(self.repo, {"f.txt": "0\n"}, "base")
        c1 = _commit(self.repo, {"f.txt": "1\n"}, "c1")
        _git(self.repo, "checkout", "-q", "--detach", c0)

        # Simulate a non-conflict cherry-pick failure (e.g., promisor lazy-fetch exit 128)
        # where CHERRY_PICK_HEAD is never created.
        real_git = update.git

        def fake_git(
            repo: Path, *args: str, **kwargs: Any
        ) -> subprocess.CompletedProcess[str]:
            if "cherry-pick" in args and "--abort" not in args:
                return subprocess.CompletedProcess(
                    args=("git", *args),
                    returncode=128,
                    stdout="",
                    stderr="fetch failed",
                )
            return real_git(repo, *args, **kwargs)

        with (
            mock.patch.object(update, "git", side_effect=fake_git),
            self.assertRaises(update.Paused),
        ):
            update.pick(self.spec, self.repo, "NixOS/nixpkgs", c1, cache=self.repo)

    def test_landed_ignores_user_diff_noprefix_config(self) -> None:
        c0 = _commit(self.repo, {"f.txt": "old\n"}, "base")
        c1 = _commit(self.repo, {"f.txt": "new\n"}, "change")
        _git(self.repo, "config", "diff.noprefix", "true")
        patch = update.diff_patch(self.repo, c0, c1)
        self.assertTrue(update.landed(self.repo, patch))

    def test_apply_file_context_shifted_landed_patch_raises_rule10(self) -> None:
        base_lines = [f"L{i}" for i in range(1, 10)]
        c0 = _commit(self.repo, {"f.txt": "\n".join(base_lines) + "\n"}, "base")
        _git(self.repo, "checkout", "-q", "-b", "topic")
        patched = list(base_lines)
        patched[4] = "CHANGED"
        _commit(self.repo, {"f.txt": "\n".join(patched) + "\n"}, "change")
        patch_text = _git(self.repo, "format-patch", "-1", "--stdout", f"{c0}..HEAD")
        patch_file = self.root / "fix.patch"
        patch_file.write_text(patch_text + "\n", encoding="utf-8")

        _git(self.repo, "checkout", "-q", "master")
        ch = list(patched)
        ch[2] = "SHIFT"
        _commit(self.repo, {"f.txt": "\n".join(ch) + "\n"}, "channel")

        with self.assertRaisesRegex(update.Die, "rule 10"):
            update.apply_file(
                self.spec,
                self.repo,
                update.PatchFile(patch_file, self.root),
                cache=self.repo,
            )

    def test_replay_fetches_range_base_with_prefer_upstream(self) -> None:
        calls: list[tuple[str, str, bool]] = []

        def fake_fetch_rev(
            _spec: update.Spec,
            _repo: Path,
            source: str,
            rev: str,
            *,
            prefer_upstream: bool = False,
        ) -> None:
            calls.append((source, rev, prefer_upstream))

        span = update.Range("Sirius902/nixpkgs", "a" * 40, "b" * 40)
        with (
            mock.patch.object(update, "fetch_rev", side_effect=fake_fetch_rev),
            mock.patch.object(update, "pick_span"),
        ):
            update.replay(self.spec, self.repo, (span,), cache=self.repo)

        self.assertEqual(
            calls,
            [
                ("Sirius902/nixpkgs", "a" * 40, True),
                ("Sirius902/nixpkgs", "b" * 40, False),
            ],
        )

    def test_push_repushing_previously_pinned_commit_succeeds(self) -> None:
        bare = _init_repo(self.root / "remote.git", bare=True)
        c0 = _commit(self.repo, {"f.txt": "0\n"}, "base")
        c1 = _commit(self.repo, {"f.txt": "1\n"}, "patch")

        def local_ls_remote(_source: str, ref: str) -> str | None:
            out = _git(bare, "for-each-ref", "--format=%(objectname) %(refname)", ref)
            return out.split()[0] if out else None

        def local_fetch_tree(_source: str, _ref: str, rev: str) -> str:
            return _git(bare, "rev-parse", f"{rev}^{{tree}}")

        with (
            mock.patch.object(update, "ls_remote", side_effect=local_ls_remote),
            mock.patch.object(update, "fetch_tree", side_effect=local_fetch_tree),
        ):
            # 1. Push c0 (creates annotated pin tag for c0).
            _git(self.repo, "checkout", "-q", "--detach", c0)
            update.push(self.spec, self.repo, remote_override=str(bare))
            # 2. Push c1 (moves branch forward).
            _git(self.repo, "checkout", "-q", "--detach", c1)
            update.push(self.spec, self.repo, remote_override=str(bare))
            # 3. Re-push c0 (e.g. patch dropped -> back to base): must NOT fail on existing annotated tag!
            _git(self.repo, "checkout", "-q", "--detach", c0)
            update.push(self.spec, self.repo, remote_override=str(bare))

        self.assertEqual(
            local_ls_remote("Sirius902/nixpkgs", "refs/heads/nixos-config"), c0
        )

        # Dry-run on c1 must not move remote branch or create c1's new push.
        _git(self.repo, "checkout", "-q", "--detach", c1)
        with (
            mock.patch.object(update, "ls_remote", side_effect=local_ls_remote),
            mock.patch.object(update, "fetch_tree", side_effect=local_fetch_tree),
        ):
            update.push(self.spec, self.repo, dry_run=True, remote_override=str(bare))
        self.assertEqual(
            local_ls_remote("Sirius902/nixpkgs", "refs/heads/nixos-config"), c0
        )

    def test_write_text_atomic_sets_0644_permissions(self) -> None:
        target = self.root / "pins.json"
        update.write_text_atomic(target, "{}\n")
        self.assertEqual(stat.S_IMODE(target.stat().st_mode), 0o644)
        self.assertEqual(target.read_text(encoding="utf-8"), "{}\n")


class PrunePinsTests(unittest.TestCase):
    def test_locked_nixpkgs_rev_follows_nested_paths_and_handles_cycles(self) -> None:
        prune_pins = _load_prune_pins()
        with tempfile.TemporaryDirectory() as tmp:
            lock_file = Path(tmp) / "flake.lock"
            lock_data = {
                "root": "root",
                "nodes": {
                    "root": {
                        "inputs": {"parent": "parent_node", "nixpkgs": ["parent", "np"]}
                    },
                    "parent_node": {"inputs": {"np": "real_nixpkgs"}},
                    "real_nixpkgs": {"locked": {"rev": "c" * 40}},
                },
            }
            lock_file.write_text(json.dumps(lock_data), encoding="utf-8")
            self.assertEqual(prune_pins.locked_nixpkgs_rev(lock_file), "c" * 40)

            cyclic_data = {
                "root": "root",
                "nodes": {
                    "root": {"inputs": {"a": ["b"], "b": ["a"], "nixpkgs": ["a"]}},
                },
            }
            lock_file.write_text(json.dumps(cyclic_data), encoding="utf-8")
            self.assertIsNone(prune_pins.locked_nixpkgs_rev(lock_file))


if __name__ == "__main__":
    unittest.main()
