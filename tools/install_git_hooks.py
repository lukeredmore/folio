#!/usr/bin/env python3
"""
Installs (or uninstalls) Folio's shared Git hooks (`reference-transaction` and
`post-merge`) into the repository's shared Git hooks directory so orphaned
worktree build artifacts are cleaned up automatically across all worktrees.

Any pre-existing non-Folio hook is preserved as `<hook>.local` and chained.
"""

from __future__ import annotations

import argparse
import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path


MANAGED_MARKER = "# FOLIO_MANAGED_GIT_HOOK"
HOOK_NAMES = ("reference-transaction", "post-merge")
FALLBACK_SCRIPT_NAME = "folio_cleanup_worktree_builds.py"


def resolve_git_hooks_dir(repo_dir: Path) -> Path:
    env = dict(os.environ)
    for key in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"):
        env.pop(key, None)

    hooks_proc = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "--path-format=absolute", "--git-path", "hooks"],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    )
    return Path(hooks_proc.stdout.decode("utf-8", errors="replace").strip()).resolve()


def resolve_source_root(explicit_source: Path | None) -> Path:
    if explicit_source is not None:
        return explicit_source.resolve()

    script_root = Path(__file__).resolve().parent.parent
    if (script_root / ".githooks").is_dir() and (script_root / "tools" / "cleanup_worktree_builds.py").is_file():
        return script_root

    ws_env = os.environ.get("BUILD_WORKSPACE_DIRECTORY")
    if ws_env:
        ws_path = Path(ws_env).resolve()
        if (ws_path / ".githooks").is_dir():
            return ws_path

    raise FileNotFoundError("Could not locate `.githooks` and `tools/cleanup_worktree_builds.py`.")


def is_folio_managed(hook_path: Path) -> bool:
    if not hook_path.is_file():
        return False
    try:
        return MANAGED_MARKER in hook_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return False


def make_executable(path: Path) -> None:
    mode = path.stat().st_mode
    path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def install_hooks(repo_dir: Path, source_root: Path) -> Path:
    hooks_dir = resolve_git_hooks_dir(repo_dir)
    hooks_dir.mkdir(parents=True, exist_ok=True)

    source_hooks_dir = source_root / ".githooks"
    if hooks_dir.resolve() != source_hooks_dir.resolve():
        fallback_dst = hooks_dir / FALLBACK_SCRIPT_NAME
        shutil.copy2(source_root / "tools" / "cleanup_worktree_builds.py", fallback_dst)
        make_executable(fallback_dst)

        for hook_name in HOOK_NAMES:
            src_hook = source_hooks_dir / hook_name
            dst_hook = hooks_dir / hook_name
            backup_hook = hooks_dir / f"{hook_name}.local"

            if dst_hook.exists() and not is_folio_managed(dst_hook):
                if not backup_hook.exists():
                    dst_hook.rename(backup_hook)
                    print(f"Preserved existing {hook_name} hook as {backup_hook}")

            shutil.copy2(src_hook, dst_hook)
            make_executable(dst_hook)
    else:
        for hook_name in HOOK_NAMES:
            make_executable(source_hooks_dir / hook_name)

    return hooks_dir


def uninstall_hooks(repo_dir: Path) -> Path:
    hooks_dir = resolve_git_hooks_dir(repo_dir)
    fallback_dst = hooks_dir / FALLBACK_SCRIPT_NAME
    if fallback_dst.is_file():
        fallback_dst.unlink()

    for hook_name in HOOK_NAMES:
        dst_hook = hooks_dir / hook_name
        backup_hook = hooks_dir / f"{hook_name}.local"
        if is_folio_managed(dst_hook) and dst_hook.parent.name != ".githooks":
            dst_hook.unlink()
            if backup_hook.exists():
                backup_hook.rename(dst_hook)
                print(f"Restored previous {hook_name} hook from {backup_hook}")

    return hooks_dir


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Install or uninstall Folio's shared Git hooks for orphaned worktree build cleanup."
    )
    parser.add_argument(
        "--repo",
        type=Path,
        default=None,
        help="Path inside any Folio checkout or worktree (defaults to BUILD_WORKSPACE_DIRECTORY or cwd).",
    )
    parser.add_argument(
        "--source-root",
        type=Path,
        default=None,
        help=argparse.SUPPRESS,
    )
    parser.add_argument(
        "--uninstall",
        action="store_true",
        help="Remove Folio-managed Git hooks and restore any `.local` backups.",
    )
    parser.add_argument(
        "--cleanup-now",
        action="store_true",
        help="Immediately run a foreground worktree build cleanup pass after installing hooks.",
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    ws_env = os.environ.get("BUILD_WORKSPACE_DIRECTORY")
    repo_dir = args.repo if args.repo is not None else (Path(ws_env) if ws_env else Path.cwd())

    if args.uninstall:
        hooks_dir = uninstall_hooks(repo_dir)
        print(f"Uninstalled Folio worktree cleanup Git hooks from {hooks_dir}")
        return 0

    source_root = resolve_source_root(args.source_root)
    hooks_dir = install_hooks(repo_dir, source_root)
    print(f"Installed Folio worktree cleanup Git hooks ({', '.join(HOOK_NAMES)}) in {hooks_dir}")

    if args.cleanup_now:
        cleanup_script = source_root / "tools" / "cleanup_worktree_builds.py"
        return subprocess.call([sys.executable, str(cleanup_script), "--repo", str(repo_dir)])

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
