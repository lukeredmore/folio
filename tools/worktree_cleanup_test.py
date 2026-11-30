#!/usr/bin/env python3
"""End-to-end tests for Folio worktree build cleanup and Git hooks."""

from __future__ import annotations

import hashlib
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


def md5_hex(text: str) -> str:
    return hashlib.md5(text.encode("utf-8", errors="surrogateescape")).hexdigest()


def find_runfile(rel_path: str) -> Path:
    candidates = [
        Path.cwd() / rel_path,
        Path(__file__).resolve().parent.parent / rel_path,
    ]
    runfiles_dir = os.environ.get("RUNFILES_DIR")
    if runfiles_dir:
        candidates.append(Path(runfiles_dir) / "_main" / rel_path)
    for candidate in candidates:
        if candidate.exists():
            return candidate.resolve()
    raise FileNotFoundError(f"Missing runfile: {rel_path}")


class WorktreeCleanupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp_dir = Path(tempfile.mkdtemp(prefix="folio_wt_cleanup_")).resolve()
        self.remote_repo = self.temp_dir / "remote.git"
        self.main_repo = self.temp_dir / "main_repo"
        self.bazel_root = self.temp_dir / "bazel_user_root"
        self.bazel_root.mkdir(parents=True, exist_ok=True)

        self.source_root = self.temp_dir / "hook_sources"
        (self.source_root / ".githooks").mkdir(parents=True)
        (self.source_root / "tools").mkdir(parents=True)

        shutil.copy2(
            find_runfile(".githooks/reference-transaction"),
            self.source_root / ".githooks" / "reference-transaction",
        )
        shutil.copy2(
            find_runfile(".githooks/post-merge"),
            self.source_root / ".githooks" / "post-merge",
        )
        shutil.copy2(
            find_runfile("tools/cleanup_worktree_builds.py"),
            self.source_root / "tools" / "cleanup_worktree_builds.py",
        )
        shutil.copy2(
            find_runfile("tools/install_git_hooks.py"),
            self.source_root / "tools" / "install_git_hooks.py",
        )
        for script in (
            self.source_root / ".githooks" / "reference-transaction",
            self.source_root / ".githooks" / "post-merge",
            self.source_root / "tools" / "cleanup_worktree_builds.py",
            self.source_root / "tools" / "install_git_hooks.py",
        ):
            script.chmod(script.stat().st_mode | stat.S_IXUSR)

        self._git(["init", "--bare", "-b", "main", str(self.remote_repo)])
        self._git(["clone", str(self.remote_repo), str(self.main_repo)])
        self._git(["config", "user.email", "test@example.com"], cwd=self.main_repo)
        self._git(["config", "user.name", "Folio Test"], cwd=self.main_repo)

        self._populate_folio_skeleton(self.main_repo)
        self._git(["add", "."], cwd=self.main_repo)
        self._git(["commit", "-m", "initial commit"], cwd=self.main_repo)
        self._git(["push", "-u", "origin", "main"], cwd=self.main_repo)

        subprocess.run(
            [
                sys.executable,
                str(self.source_root / "tools" / "install_git_hooks.py"),
                "--repo",
                str(self.main_repo),
                "--source-root",
                str(self.source_root),
            ],
            env=self._test_env(),
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

    def tearDown(self) -> None:
        def unlock_readonly(func, path_str, _exc):
            os.chmod(os.path.dirname(path_str), 0o700)
            os.chmod(path_str, 0o700)
            func(path_str)

        if sys.version_info >= (3, 12):
            shutil.rmtree(self.temp_dir, onexc=unlock_readonly)
        else:
            shutil.rmtree(self.temp_dir, onerror=unlock_readonly)

    def _test_env(self) -> dict[str, str]:
        env = dict(os.environ)
        for key in (
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
            "BUILD_WORKSPACE_DIRECTORY",
        ):
            env.pop(key, None)
        env["FOLIO_BAZEL_OUTPUT_USER_ROOT"] = str(self.bazel_root)
        env["FOLIO_CLEANUP_FOREGROUND"] = "1"
        return env

    def _git(self, args: list[str], *, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
        cmd = ["git"]
        if cwd is not None:
            cmd.extend(["-C", str(cwd)])
        cmd.extend(args)
        return subprocess.run(
            cmd,
            env=self._test_env(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )

    def _populate_folio_skeleton(self, root: Path) -> None:
        (root / ".gitignore").write_text(
            "target/\n.build/\n.swiftpm/\nDerivedData/\nbazel-*\n.bsp/\n.sourcekit-lsp/\nFolio.app/\nFolio.dmg\n",
            encoding="utf-8",
        )
        (root / "MODULE.bazel").write_text('module(name = "folio")\n', encoding="utf-8")
        for subdir in ("core", "macos", "Sources"):
            (root / subdir).mkdir(parents=True, exist_ok=True)
            (root / subdir / "README.md").write_text(f"# {subdir}\n", encoding="utf-8")
        (root / "tools").mkdir(parents=True, exist_ok=True)
        shutil.copy2(
            self.source_root / "tools" / "cleanup_worktree_builds.py",
            root / "tools" / "cleanup_worktree_builds.py",
        )

    def _create_fake_build_artifacts(
        self,
        ws_path: Path,
        *,
        folio_markers: bool = True,
        create_in_tree: bool = True,
    ) -> Path:
        digest = md5_hex(str(ws_path.resolve()))
        out_base = self.bazel_root / digest
        execroot = out_base / "execroot" / "_main"
        execroot.mkdir(parents=True, exist_ok=True)
        (out_base / "DO_NOT_BUILD_HERE").write_text(f"{ws_path.resolve()}\n", encoding="utf-8")
        (out_base / "README").write_text(f"WORKSPACE: {ws_path.resolve()}\n", encoding="utf-8")

        if folio_markers:
            for marker in ("MODULE.bazel", "core", "macos", "Sources"):
                (execroot / marker).symlink_to(ws_path / marker)

        readonly_dir = out_base / "external" / "readonly_crate"
        readonly_dir.mkdir(parents=True, exist_ok=True)
        readonly_file = readonly_dir / "lib.rs"
        readonly_file.write_text("pub fn cached() {}\n", encoding="utf-8")
        readonly_file.chmod(0o444)
        readonly_dir.chmod(0o555)

        if create_in_tree and ws_path.is_dir():
            (ws_path / "bazel-bin").symlink_to(execroot)
            (ws_path / "target" / "debug").mkdir(parents=True, exist_ok=True)
            (ws_path / "target" / "debug" / "libfolio.rlib").write_bytes(b"x" * 4096)
            (ws_path / ".bsp").mkdir(exist_ok=True)
            (ws_path / ".bsp" / "skbsp.json").write_text("{}\n", encoding="utf-8")
            (ws_path / ".sourcekit-lsp").mkdir(exist_ok=True)
            (ws_path / "DerivedData").mkdir(exist_ok=True)
            (ws_path / "Folio.dmg").write_bytes(b"dmg" * 512)

        return out_base

    def test_git_merge_hook_cleans_merged_worktree_and_preserves_active_ones(self) -> None:
        main_out = self._create_fake_build_artifacts(self.main_repo)

        wt_merged = self.temp_dir / "wt_merged"
        self._git(["worktree", "add", str(wt_merged), "-b", "feat_merged", "main"], cwd=self.main_repo)
        (wt_merged / "Sources" / "feature.swift").write_text("let merged = true\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_merged)
        self._git(["commit", "-m", "add feature"], cwd=wt_merged)
        merged_out = self._create_fake_build_artifacts(wt_merged)

        wt_fresh = self.temp_dir / "wt_fresh"
        self._git(["worktree", "add", str(wt_fresh), "-b", "feat_fresh", "main"], cwd=self.main_repo)
        fresh_out = self._create_fake_build_artifacts(wt_fresh)

        wt_unmerged = self.temp_dir / "wt_unmerged"
        self._git(["worktree", "add", str(wt_unmerged), "-b", "feat_unmerged", "main"], cwd=self.main_repo)
        (wt_unmerged / "Sources" / "wip.swift").write_text("let wip = 1\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_unmerged)
        self._git(["commit", "-m", "unmerged wip"], cwd=wt_unmerged)
        unmerged_out = self._create_fake_build_artifacts(wt_unmerged)

        self._git(["merge", "--no-ff", "feat_merged", "-m", "Merge feat_merged"], cwd=self.main_repo)

        self.assertFalse(merged_out.exists(), "Merged worktree Bazel output_base must be removed")
        self.assertFalse((wt_merged / "target").exists(), "Merged worktree target/ must be removed")
        self.assertFalse((wt_merged / ".bsp").exists(), "Merged worktree .bsp/ must be removed")
        self.assertFalse((wt_merged / "bazel-bin").is_symlink(), "Merged worktree bazel-bin symlink must be removed")
        self.assertFalse((wt_merged / "Folio.dmg").exists(), "Merged worktree Folio.dmg must be removed")
        self.assertTrue(
            (wt_merged / "Sources" / "feature.swift").is_file(),
            "Tracked source files in merged worktree must remain untouched",
        )

        self.assertTrue(main_out.exists(), "Primary checkout output_base must never be removed")
        self.assertTrue((self.main_repo / "target").exists(), "Primary checkout target/ must never be removed")
        self.assertTrue(fresh_out.exists(), "Fresh unstarted worktree output_base must be preserved")
        self.assertTrue((wt_fresh / "target").exists(), "Fresh unstarted worktree target/ must be preserved")
        self.assertTrue(unmerged_out.exists(), "Active unmerged worktree output_base must be preserved")

    def test_deleted_worktree_and_branch_deletion_hook_reclaims_orphans(self) -> None:
        wt_deleted = self.temp_dir / "wt_deleted"
        self._git(["worktree", "add", str(wt_deleted), "-b", "feat_deleted", "main"], cwd=self.main_repo)
        deleted_out = self._create_fake_build_artifacts(wt_deleted)

        already_pruned_ws = self.temp_dir / "wt_already_pruned"
        already_pruned_ws.mkdir()
        already_pruned_out = self._create_fake_build_artifacts(
            already_pruned_ws,
            folio_markers=True,
            create_in_tree=False,
        )
        shutil.rmtree(already_pruned_ws)

        other_repo_ws = self.temp_dir / "other_unrelated_bazel_project"
        other_repo_ws.mkdir()
        unrelated_out = self._create_fake_build_artifacts(
            other_repo_ws,
            folio_markers=False,
            create_in_tree=False,
        )
        shutil.rmtree(other_repo_ws)

        shutil.rmtree(wt_deleted)

        self._git(["branch", "temp_trigger", "main"], cwd=self.main_repo)
        self._git(["branch", "-d", "temp_trigger"], cwd=self.main_repo)

        self.assertFalse(deleted_out.exists(), "Prunable deleted worktree output_base must be removed")
        self.assertFalse(already_pruned_out.exists(), "Already-pruned Folio output_base must be removed")
        self.assertTrue(unrelated_out.exists(), "Unrelated non-Folio Bazel output_base must never be touched")

        wt_list = self._git(["worktree", "list", "--porcelain"], cwd=self.main_repo).stdout
        self.assertNotIn("wt_deleted", wt_list, "Prunable worktree metadata must be pruned")

    def test_squash_merge_remote_prune_cleans_clean_worktree_but_skips_dirty_or_locked(self) -> None:
        wt_squash = self.temp_dir / "wt_squash"
        self._git(["worktree", "add", str(wt_squash), "-b", "feat_squash", "main"], cwd=self.main_repo)
        (wt_squash / "Sources" / "squash.swift").write_text("let a = 1\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_squash)
        self._git(["commit", "-m", "squash part 1"], cwd=wt_squash)
        (wt_squash / "Sources" / "squash.swift").write_text("let a = 2\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_squash)
        self._git(["commit", "-m", "squash part 2"], cwd=wt_squash)
        self._git(["push", "-u", "origin", "feat_squash"], cwd=wt_squash)
        squash_out = self._create_fake_build_artifacts(wt_squash)

        wt_dirty = self.temp_dir / "wt_dirty"
        self._git(["worktree", "add", str(wt_dirty), "-b", "feat_dirty", "main"], cwd=self.main_repo)
        (wt_dirty / "Sources" / "dirty.swift").write_text("let d = 1\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_dirty)
        self._git(["commit", "-m", "dirty branch"], cwd=wt_dirty)
        self._git(["push", "-u", "origin", "feat_dirty"], cwd=wt_dirty)
        (wt_dirty / "Sources" / "dirty.swift").write_text("let uncommitted_edit = 2\n", encoding="utf-8")
        dirty_out = self._create_fake_build_artifacts(wt_dirty)

        wt_locked = self.temp_dir / "wt_locked"
        self._git(["worktree", "add", str(wt_locked), "-b", "feat_locked", "main"], cwd=self.main_repo)
        (wt_locked / "Sources" / "locked.swift").write_text("let l = 1\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_locked)
        self._git(["commit", "-m", "locked branch"], cwd=wt_locked)
        self._git(["push", "-u", "origin", "feat_locked"], cwd=wt_locked)
        self._git(["worktree", "lock", str(wt_locked)], cwd=self.main_repo)
        locked_out = self._create_fake_build_artifacts(wt_locked)

        (self.main_repo / "Sources" / "squash.swift").write_text("let a = 2\n", encoding="utf-8")
        self._git(["add", "."], cwd=self.main_repo)
        self._git(["commit", "-m", "Squashed PR (#42)"], cwd=self.main_repo)
        self._git(["push", "origin", "main"], cwd=self.main_repo)

        for remote_branch in ("feat_squash", "feat_dirty", "feat_locked"):
            self._git(["--git-dir", str(self.remote_repo), "branch", "-D", remote_branch])

        self._git(["fetch", "--prune"], cwd=self.main_repo)

        self.assertFalse(squash_out.exists(), "Squash-merged [gone] worktree output_base must be removed")
        self.assertFalse((wt_squash / "target").exists(), "Squash-merged worktree target/ must be removed")
        self.assertTrue(dirty_out.exists(), "Dirty worktree must NOT be cleaned even if upstream is gone")
        self.assertTrue((wt_dirty / "target").exists(), "Dirty worktree target/ must be preserved")
        self.assertTrue(locked_out.exists(), "Locked worktree must NOT be cleaned")

    def test_installer_chains_existing_local_hook_and_dry_run_mutates_nothing(self) -> None:
        custom_repo = self.temp_dir / "custom_repo"
        self._git(["clone", str(self.remote_repo), str(custom_repo)])
        self._git(["config", "user.email", "test@example.com"], cwd=custom_repo)
        self._git(["config", "user.name", "Folio Test"], cwd=custom_repo)

        marker_file = self.temp_dir / "chained_hook_ran.txt"
        existing_hook = custom_repo / ".git" / "hooks" / "post-merge"
        existing_hook.write_text(
            f"#!/bin/sh\necho ran >> '{marker_file}'\n",
            encoding="utf-8",
        )
        existing_hook.chmod(0o755)

        subprocess.run(
            [
                sys.executable,
                str(self.source_root / "tools" / "install_git_hooks.py"),
                "--repo",
                str(custom_repo),
                "--source-root",
                str(self.source_root),
            ],
            env=self._test_env(),
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.assertTrue((custom_repo / ".git" / "hooks" / "post-merge.local").is_file())

        wt_done = self.temp_dir / "custom_wt_done"
        self._git(["worktree", "add", str(wt_done), "-b", "done_branch", "main"], cwd=custom_repo)
        (wt_done / "Sources" / "done.swift").write_text("let done = true\n", encoding="utf-8")
        self._git(["add", "."], cwd=wt_done)
        self._git(["commit", "-m", "done work"], cwd=wt_done)
        done_out = self._create_fake_build_artifacts(wt_done)

        dry = subprocess.run(
            [
                sys.executable,
                str(self.source_root / "tools" / "cleanup_worktree_builds.py"),
                "--repo",
                str(custom_repo),
                "--dry-run",
            ],
            env=self._test_env(),
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )
        self.assertIn("no orphaned worktree build artifacts found", dry.stdout)
        self.assertTrue(done_out.exists())

        self._git(["merge", "--no-ff", "done_branch", "-m", "Merge done_branch"], cwd=custom_repo)
        self.assertTrue(marker_file.is_file(), "Pre-existing post-merge.local hook must still run")
        self.assertFalse(done_out.exists(), "Folio post-merge hook must also clean merged worktree")

        subprocess.run(
            [
                sys.executable,
                str(self.source_root / "tools" / "install_git_hooks.py"),
                "--repo",
                str(custom_repo),
                "--uninstall",
            ],
            env=self._test_env(),
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        self.assertFalse((custom_repo / ".git" / "hooks" / "post-merge.local").exists())
        self.assertIn("chained_hook_ran.txt", existing_hook.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
