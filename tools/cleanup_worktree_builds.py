#!/usr/bin/env python3
"""
Cleans up orphaned Bazel output bases and untracked per-worktree build artifacts
when Folio Git worktrees are deleted or their branches are merged/deleted.

Safety invariants:
  - Never touches the primary checkout (`main` working tree).
  - Never touches the currently active worktree unless `--include-current` is passed.
  - Never touches locked worktrees or worktrees with uncommitted/untracked source files.
  - Never touches freshly created branches that have not made any commits yet.
  - Never deletes any Git-tracked file inside an existing worktree.
  - Only removes orphaned Bazel output bases verified to belong to Folio.
"""

from __future__ import annotations

import argparse
import fcntl
import getpass
import hashlib
import os
import shutil
import signal
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Iterable, Optional


FOLIO_EXECROOT_MARKERS = ("MODULE.bazel", "core", "macos", "Sources")

IN_WORKTREE_ARTIFACT_NAMES = (
    "target",
    ".build",
    ".swiftpm",
    "DerivedData",
    "xcuserdata",
    ".bsp",
    ".sourcekit-lsp",
    "Folio.app",
    "Folio.dmg",
    ".folio_dmg_graph_hash",
    "folio-markdown-outline.tar.gz",
)

GIT_ENV_OVERRIDES = (
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_PREFIX",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_QUARANTINE_PATH",
)

DEFAULT_BRANCH_NAMES = ("main", "master")
MAX_HOOK_LOG_LINES = 200


@dataclass
class WorktreeInfo:
    path: Path
    head: str = ""
    branch: Optional[str] = None
    is_primary: bool = False
    locked: bool = False
    prunable: bool = False


@dataclass
class CleanupAction:
    target_label: str
    reason: str
    removed_paths: list[Path] = field(default_factory=list)
    reclaimed_bytes: int = 0


def sanitized_git_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in GIT_ENV_OVERRIDES:
        env.pop(key, None)
    return env


def run_git(
    args: list[str],
    *,
    cwd: Optional[Path] = None,
    git_dir: Optional[Path] = None,
    check: bool = True,
) -> subprocess.CompletedProcess[bytes]:
    cmd = ["git"]
    if git_dir is not None:
        cmd.append(f"--git-dir={git_dir}")
    if cwd is not None:
        cmd.extend(["-C", str(cwd)])
    cmd.extend(args)
    return subprocess.run(
        cmd,
        env=sanitized_git_env(),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=check,
    )


def resolve_repo_context(repo_hint: Path, *, explicit_repo: bool) -> tuple[Path, Optional[Path]]:
    """Returns (git_common_dir, current_worktree_toplevel_or_None)."""
    raw_env = dict(os.environ)
    use_raw_git_env = not explicit_repo and "BUILD_WORKSPACE_DIRECTORY" not in raw_env
    env = raw_env if use_raw_git_env else sanitized_git_env()
    probe_cwd = repo_hint if repo_hint.is_dir() else repo_hint.parent

    common_proc = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=str(probe_cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    )
    common_dir = Path(common_proc.stdout.decode("utf-8", errors="replace").strip()).resolve()

    top_proc = subprocess.run(
        ["git", "rev-parse", "--path-format=absolute", "--show-toplevel"],
        cwd=str(probe_cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    current_wt: Optional[Path] = None
    if top_proc.returncode == 0:
        top_text = top_proc.stdout.decode("utf-8", errors="replace").strip()
        if top_text:
            current_wt = Path(top_text).resolve()
    return common_dir, current_wt


def default_bazel_output_user_roots() -> list[Path]:
    env_override = os.environ.get("FOLIO_BAZEL_OUTPUT_USER_ROOT")
    if env_override:
        return [Path(env_override)]

    username = os.environ.get("USER") or getpass.getuser()
    roots: list[Path] = []
    if sys.platform == "darwin":
        roots.append(Path.home() / "Library" / "Caches" / "bazel" / f"_bazel_{username}")
        roots.append(Path("/private/var/tmp") / f"_bazel_{username}")
    else:
        roots.append(Path.home() / ".cache" / "bazel" / f"_bazel_{username}")
        roots.append(Path("/var/tmp") / f"_bazel_{username}")
    return [root for root in roots if root.is_dir()]


def parse_worktrees(common_dir: Path) -> list[WorktreeInfo]:
    proc = run_git(["worktree", "list", "--porcelain", "-z"], git_dir=common_dir)
    tokens = proc.stdout.split(b"\x00")
    worktrees: list[WorktreeInfo] = []
    current: Optional[WorktreeInfo] = None

    for raw_token in tokens:
        token = raw_token.decode("utf-8", errors="surrogateescape")
        if not token:
            if current is not None:
                worktrees.append(current)
                current = None
            continue
        if token.startswith("worktree "):
            if current is not None:
                worktrees.append(current)
            current = WorktreeInfo(
                path=Path(token[len("worktree ") :]),
                is_primary=(len(worktrees) == 0),
            )
        elif current is None:
            continue
        elif token.startswith("HEAD "):
            current.head = token[len("HEAD ") :].strip()
        elif token.startswith("branch "):
            current.branch = token[len("branch ") :].strip()
        elif token == "locked" or token.startswith("locked "):
            current.locked = True
        elif token == "prunable" or token.startswith("prunable "):
            current.prunable = True

    if current is not None:
        worktrees.append(current)
    return worktrees


def find_main_refs(common_dir: Path) -> list[str]:
    candidates = [
        "refs/heads/main",
        "refs/remotes/origin/main",
        "refs/heads/master",
        "refs/remotes/origin/master",
    ]
    sym_proc = run_git(
        ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"],
        git_dir=common_dir,
        check=False,
    )
    if sym_proc.returncode == 0:
        sym = sym_proc.stdout.decode("utf-8", errors="replace").strip()
        if sym and sym not in candidates:
            candidates.append(sym)

    existing: list[str] = []
    for ref in candidates:
        verify = run_git(["rev-parse", "--verify", "-q", f"{ref}^{{commit}}"], git_dir=common_dir, check=False)
        if verify.returncode == 0:
            existing.append(ref)
    return existing


def is_worktree_clean(wt_path: Path) -> bool:
    proc = run_git(
        ["status", "--porcelain", "--untracked-files=normal"],
        cwd=wt_path,
        check=False,
    )
    if proc.returncode != 0:
        return False
    return proc.stdout.strip() == b""


def branch_upstream_is_gone(common_dir: Path, branch_ref: str) -> bool:
    proc = run_git(
        [
            "for-each-ref",
            "--format=%(upstream:short)|%(upstream:track)",
            branch_ref,
        ],
        git_dir=common_dir,
        check=False,
    )
    if proc.returncode != 0:
        return False
    line = proc.stdout.decode("utf-8", errors="replace").strip()
    if "|" not in line:
        return False
    upstream_short, upstream_track = line.split("|", 1)
    if upstream_track != "[gone]":
        return False
    for default_name in DEFAULT_BRANCH_NAMES:
        if upstream_short == default_name or upstream_short.endswith(f"/{default_name}"):
            return False
    return bool(upstream_short)


def branch_is_fresh_unstarted(common_dir: Path, branch_ref: str) -> bool:
    """Returns True if the branch reflog only shows initial creation from main/HEAD with no commits."""
    proc = run_git(
        ["reflog", "show", "--format=%gs", branch_ref],
        git_dir=common_dir,
        check=False,
    )
    if proc.returncode != 0:
        return False
    entries = [
        line.strip()
        for line in proc.stdout.decode("utf-8", errors="replace").splitlines()
        if line.strip()
    ]
    if not entries:
        return False
    for entry in entries:
        if not entry.startswith("branch: Created from "):
            return False
        source = entry[len("branch: Created from ") :].strip()
        is_base_source = (
            source == "HEAD"
            or source in DEFAULT_BRANCH_NAMES
            or any(
                source == f"origin/{name}"
                or source == f"refs/heads/{name}"
                or source == f"refs/remotes/origin/{name}"
                for name in DEFAULT_BRANCH_NAMES
            )
            or all(ch in "0123456789abcdef" for ch in source.lower())
        )
        if not is_base_source:
            return False
    return True


def detached_worktree_has_prior_activity(wt_path: Path) -> bool:
    proc = run_git(
        ["reflog", "show", "--format=%gs", "HEAD"],
        cwd=wt_path,
        check=False,
    )
    if proc.returncode != 0:
        return False
    entries = [
        line.strip()
        for line in proc.stdout.decode("utf-8", errors="replace").splitlines()
        if line.strip()
    ]
    return len(entries) > 1


def is_ancestor(common_dir: Path, commit_oid: str, target_ref: str) -> bool:
    proc = run_git(
        ["merge-base", "--is-ancestor", commit_oid, target_ref],
        git_dir=common_dir,
        check=False,
    )
    return proc.returncode == 0


def all_commits_cherry_applied(common_dir: Path, target_ref: str, commit_oid: str) -> bool:
    proc = run_git(
        ["cherry", target_ref, commit_oid],
        git_dir=common_dir,
        check=False,
    )
    if proc.returncode != 0:
        return False
    lines = [
        line.strip()
        for line in proc.stdout.decode("utf-8", errors="replace").splitlines()
        if line.strip()
    ]
    if not lines:
        return False
    return all(line.startswith("-") for line in lines)


def classify_existing_worktree(
    common_dir: Path,
    wt: WorktreeInfo,
    main_refs: list[str],
) -> Optional[str]:
    if not wt.head:
        return None

    if wt.branch is not None:
        short_branch = wt.branch.removeprefix("refs/heads/")
        if short_branch in DEFAULT_BRANCH_NAMES:
            return None
        if branch_upstream_is_gone(common_dir, wt.branch):
            return f"upstream deleted for {short_branch}"
        if branch_is_fresh_unstarted(common_dir, wt.branch):
            return None
        for mref in main_refs:
            if is_ancestor(common_dir, wt.head, mref):
                return f"branch {short_branch} merged into {mref}"
            if all_commits_cherry_applied(common_dir, mref, wt.head):
                return f"branch {short_branch} patch-merged into {mref}"
        return None

    if not detached_worktree_has_prior_activity(wt.path):
        return None
    for mref in main_refs:
        if is_ancestor(common_dir, wt.head, mref):
            return f"detached HEAD merged into {mref}"
        if all_commits_cherry_applied(common_dir, mref, wt.head):
            return f"detached HEAD patch-merged into {mref}"
    return None


def md5_hex(text: str) -> str:
    return hashlib.md5(text.encode("utf-8", errors="surrogateescape")).hexdigest()


def read_output_base_workspace(output_base: Path) -> Optional[Path]:
    marker = output_base / "DO_NOT_BUILD_HERE"
    if marker.is_file():
        try:
            content = marker.read_text(encoding="utf-8", errors="surrogateescape").strip()
            if content:
                return Path(content)
        except OSError:
            pass

    readme = output_base / "README"
    if readme.is_file():
        try:
            first_line = readme.read_text(encoding="utf-8", errors="surrogateescape").splitlines()[0]
            if first_line.startswith("WORKSPACE: "):
                ws = first_line[len("WORKSPACE: ") :].strip()
                if ws:
                    return Path(ws)
        except (OSError, IndexError):
            pass
    return None


def is_folio_output_base(output_base: Path) -> bool:
    execroot_main = output_base / "execroot" / "_main"
    if not execroot_main.is_dir():
        return False
    for marker in FOLIO_EXECROOT_MARKERS:
        candidate = execroot_main / marker
        if not (candidate.exists() or candidate.is_symlink()):
            return False
    return True


def find_output_bases_for_workspace(
    ws_path: Path,
    output_user_roots: Iterable[Path],
) -> list[Path]:
    candidate_hashes = {md5_hex(str(ws_path))}
    try:
        candidate_hashes.add(md5_hex(str(ws_path.resolve())))
    except OSError:
        pass

    matched: list[Path] = []
    seen: set[Path] = set()
    for root in output_user_roots:
        if not root.is_dir():
            continue
        for digest in candidate_hashes:
            candidate = root / digest
            if candidate.is_dir() and candidate not in seen:
                recorded_ws = read_output_base_workspace(candidate)
                if recorded_ws is None or _paths_equivalent(recorded_ws, ws_path):
                    seen.add(candidate)
                    matched.append(candidate)
    return matched


def _paths_equivalent(first: Path, second: Path) -> bool:
    if first == second:
        return True
    try:
        return first.resolve() == second.resolve()
    except OSError:
        return str(first) == str(second)


def path_disk_usage_bytes(target: Path) -> int:
    if target.is_symlink() or target.is_file():
        try:
            return target.lstat().st_size
        except OSError:
            return 0
    if not target.is_dir():
        return 0

    du_proc = subprocess.run(
        ["du", "-sk", str(target)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if du_proc.returncode == 0:
        parts = du_proc.stdout.decode("utf-8", errors="replace").strip().split()
        if parts:
            try:
                return int(parts[0]) * 1024
            except ValueError:
                pass

    total = 0
    for dirpath, dirnames, filenames in os.walk(target, followlinks=False):
        base = Path(dirpath)
        for name in filenames:
            entry = base / name
            try:
                total += entry.lstat().st_size
            except OSError:
                pass
        for name in dirnames:
            entry = base / name
            if entry.is_symlink():
                try:
                    total += entry.lstat().st_size
                except OSError:
                    pass
    return total


def stop_bazel_server_if_running(output_base: Path) -> None:
    nested_bsp = output_base / "sourcekit-bazel-bsp"
    if nested_bsp.is_dir():
        _terminate_server_dir(nested_bsp)
    _terminate_server_dir(output_base)


def _terminate_server_dir(base_dir: Path) -> None:
    pid_file = base_dir / "server" / "server.pid.txt"
    if not pid_file.is_file():
        return
    try:
        pid = int(pid_file.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return
    if pid <= 1:
        return

    if not _pid_matches_bazel_base(pid, base_dir):
        return

    try:
        os.kill(pid, signal.SIGTERM)
    except OSError:
        return

    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except OSError:
            return
        time.sleep(0.05)


def _pid_matches_bazel_base(pid: int, base_dir: Path) -> bool:
    try:
        os.kill(pid, 0)
    except OSError:
        return False

    proc = subprocess.run(
        ["ps", "-p", str(pid), "-o", "command="],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if proc.returncode != 0:
        return False
    cmdline = proc.stdout.decode("utf-8", errors="replace")
    return "bazel" in cmdline.lower() and (
        str(base_dir) in cmdline or str(base_dir.resolve()) in cmdline
    )


def force_remove_path(target: Path) -> None:
    if target.is_symlink() or target.is_file():
        try:
            target.unlink()
        except PermissionError:
            os.chmod(target.parent, 0o700)
            os.chmod(target, 0o700)
            target.unlink()
        return

    if not target.exists():
        return

    def handle_remove_readonly(func, path_str, _exc):
        parent = os.path.dirname(path_str)
        if parent:
            try:
                os.chmod(parent, 0o700)
            except OSError:
                pass
        try:
            os.chmod(path_str, 0o700)
        except OSError:
            pass
        func(path_str)

    if sys.version_info >= (3, 12):
        shutil.rmtree(target, onexc=handle_remove_readonly)
    else:
        shutil.rmtree(target, onerror=handle_remove_readonly)


def collect_in_worktree_build_artifacts(wt_path: Path) -> list[Path]:
    artifacts: list[Path] = []
    if not wt_path.is_dir():
        return artifacts

    try:
        entries = sorted(wt_path.iterdir(), key=lambda item: item.name)
    except OSError:
        return artifacts

    for entry in entries:
        if entry.is_symlink() and entry.name.startswith("bazel-"):
            artifacts.append(entry)
            continue

        is_candidate = (
            entry.name in IN_WORKTREE_ARTIFACT_NAMES
            or entry.name.endswith(".xcodeproj")
            or entry.name.endswith(".xcworkspace")
        )
        if not is_candidate:
            continue

        tracked = run_git(["ls-files", "--", entry.name], cwd=wt_path, check=False)
        if tracked.returncode == 0 and tracked.stdout.strip() == b"":
            artifacts.append(entry)

    return artifacts


def format_bytes(num_bytes: int) -> str:
    value = float(num_bytes)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if value < 1024.0 or unit == "TiB":
            if unit == "B":
                return f"{int(value)} B"
            return f"{value:.1f} {unit}"
        value /= 1024.0
    return f"{num_bytes} B"


def append_bounded_log(log_path: Path, lines: list[str]) -> None:
    if not lines:
        return
    timestamp = time.strftime("%Y-%m-%dT%H:%M:%S%z")
    existing: list[str] = []
    if log_path.is_file():
        try:
            existing = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            existing = []
    stamped = [f"[{timestamp}] {line}" for line in lines]
    combined = (existing + stamped)[-MAX_HOOK_LOG_LINES:]
    try:
        log_path.write_text("\n".join(combined) + "\n", encoding="utf-8")
    except OSError:
        pass


def perform_cleanup(
    common_dir: Path,
    current_wt: Optional[Path],
    output_user_roots: list[Path],
    *,
    dry_run: bool,
    include_current: bool,
) -> tuple[list[CleanupAction], bool]:
    worktrees = parse_worktrees(common_dir)
    main_refs = find_main_refs(common_dir)

    actions: list[CleanupAction] = []
    cleaned_output_bases: set[Path] = set()
    needs_worktree_prune = False
    known_worktree_paths: set[Path] = set()

    for wt in worktrees:
        known_worktree_paths.add(wt.path)
        wt_git_marker = wt.path / ".git"
        is_missing = not wt.path.exists() or not wt_git_marker.exists()

        if is_missing:
            if wt.is_primary:
                continue
            needs_worktree_prune = True
            bases = find_output_bases_for_workspace(wt.path, output_user_roots)
            removable = [b for b in bases if b not in cleaned_output_bases]
            if removable:
                action = CleanupAction(
                    target_label=str(wt.path),
                    reason="worktree directory removed",
                )
                for base in removable:
                    cleaned_output_bases.add(base)
                    action.reclaimed_bytes += path_disk_usage_bytes(base)
                    action.removed_paths.append(base)
                    if not dry_run:
                        stop_bazel_server_if_running(base)
                        force_remove_path(base)
                actions.append(action)
            continue

        if wt.is_primary or wt.locked:
            continue
        if not include_current and current_wt is not None and _paths_equivalent(wt.path, current_wt):
            continue
        if not is_worktree_clean(wt.path):
            continue

        reason = classify_existing_worktree(common_dir, wt, main_refs)
        if reason is None:
            continue

        bases = [
            b
            for b in find_output_bases_for_workspace(wt.path, output_user_roots)
            if b not in cleaned_output_bases
        ]
        in_tree = collect_in_worktree_build_artifacts(wt.path)
        if not bases and not in_tree:
            continue

        action = CleanupAction(target_label=str(wt.path), reason=reason)
        for base in bases:
            cleaned_output_bases.add(base)
            action.reclaimed_bytes += path_disk_usage_bytes(base)
            action.removed_paths.append(base)
            if not dry_run:
                stop_bazel_server_if_running(base)
                force_remove_path(base)

        for artifact in in_tree:
            action.reclaimed_bytes += path_disk_usage_bytes(artifact)
            action.removed_paths.append(artifact)
            if not dry_run:
                force_remove_path(artifact)

        actions.append(action)

    for root in output_user_roots:
        if not root.is_dir():
            continue
        try:
            entries = sorted(root.iterdir(), key=lambda item: item.name)
        except OSError:
            continue

        for entry in entries:
            if len(entry.name) != 32 or any(ch not in "0123456789abcdef" for ch in entry.name):
                continue
            if entry in cleaned_output_bases or not entry.is_dir():
                continue

            recorded_ws = read_output_base_workspace(entry)
            if recorded_ws is None:
                continue
            if recorded_ws.exists() and (recorded_ws / ".git").exists():
                continue

            belongs_to_folio = any(
                _paths_equivalent(recorded_ws, known) for known in known_worktree_paths
            ) or is_folio_output_base(entry)
            if not belongs_to_folio:
                continue

            cleaned_output_bases.add(entry)
            action = CleanupAction(
                target_label=str(recorded_ws),
                reason="orphaned Folio Bazel output_base for deleted worktree",
                removed_paths=[entry],
                reclaimed_bytes=path_disk_usage_bytes(entry),
            )
            if not dry_run:
                stop_bazel_server_if_running(entry)
                force_remove_path(entry)
            actions.append(action)

    pruned_worktrees = False
    if needs_worktree_prune:
        pruned_worktrees = True
        if not dry_run:
            run_git(["worktree", "prune"], git_dir=common_dir, check=False)

    return actions, pruned_worktrees


def spawn_detached_self(
    argv: list[str],
    common_dir: Path,
    current_wt: Optional[Path],
) -> int:
    filtered: list[str] = []
    skip_next = False
    for arg in argv:
        if skip_next:
            skip_next = False
            continue
        if arg == "--from-hook":
            continue
        if arg in ("--repo", "--current-worktree"):
            skip_next = True
            continue
        if arg.startswith("--repo=") or arg.startswith("--current-worktree="):
            continue
        filtered.append(arg)

    filtered.extend(["--background-worker", "--repo", str(common_dir)])
    if current_wt is not None:
        filtered.extend(["--current-worktree", str(current_wt)])

    cmd = [sys.executable, str(Path(__file__).resolve()), *filtered]
    subprocess.Popen(
        cmd,
        env=sanitized_git_env(),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Clean up orphaned Bazel output bases and build artifacts for deleted or merged Folio worktrees."
    )
    parser.add_argument(
        "--repo",
        type=Path,
        default=None,
        help="Path inside any Folio checkout or worktree (defaults to BUILD_WORKSPACE_DIRECTORY or cwd).",
    )
    parser.add_argument(
        "--current-worktree",
        type=Path,
        default=None,
        help=argparse.SUPPRESS,
    )
    parser.add_argument(
        "--bazel-output-user-root",
        type=Path,
        action="append",
        dest="output_user_roots",
        default=None,
        help="Override Bazel output_user_root directory (may be passed multiple times).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Report orphaned build artifacts that would be removed without deleting anything.",
    )
    parser.add_argument(
        "--include-current",
        action="store_true",
        help="Allow cleaning the currently checked-out worktree if its branch is merged/deleted.",
    )
    parser.add_argument(
        "--from-hook",
        action="store_true",
        help="Run asynchronously from a Git hook unless FOLIO_CLEANUP_FOREGROUND=1 is set.",
    )
    parser.add_argument(
        "--background-worker",
        action="store_true",
        help=argparse.SUPPRESS,
    )
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    args = parse_args(argv)

    explicit_repo = args.repo is not None
    repo_hint = args.repo
    if repo_hint is None:
        ws_env = os.environ.get("BUILD_WORKSPACE_DIRECTORY")
        repo_hint = Path(ws_env) if ws_env else Path.cwd()

    try:
        common_dir, detected_wt = resolve_repo_context(repo_hint, explicit_repo=explicit_repo)
    except (subprocess.CalledProcessError, OSError) as exc:
        if args.from_hook or args.background_worker:
            return 0
        print(f"cleanup_worktree_builds: failed to locate Git repository from {repo_hint}: {exc}", file=sys.stderr)
        return 1

    current_wt = args.current_worktree.resolve() if args.current_worktree is not None else detected_wt

    foreground_env = os.environ.get("FOLIO_CLEANUP_FOREGROUND", "") == "1"
    if args.from_hook and not foreground_env and not args.dry_run:
        return spawn_detached_self(argv, common_dir, current_wt)

    output_roots = (
        args.output_user_roots
        if args.output_user_roots is not None
        else default_bazel_output_user_roots()
    )

    lock_file: Optional[object] = None
    if not args.dry_run:
        lock_path = common_dir / "folio-worktree-cleanup.lock"
        try:
            lock_fd = open(lock_path, "w", encoding="utf-8")
            fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            lock_file = lock_fd
        except OSError:
            return 0

    try:
        actions, pruned_worktrees = perform_cleanup(
            common_dir,
            current_wt,
            output_roots,
            dry_run=args.dry_run,
            include_current=args.include_current,
        )
    finally:
        if lock_file is not None:
            lock_file.close()

    total_bytes = sum(item.reclaimed_bytes for item in actions)
    prefix = "[dry-run] " if args.dry_run else ""
    summary_lines: list[str] = []

    for action in actions:
        summary_lines.append(
            f"{prefix}cleaned {action.target_label} ({action.reason}) — {format_bytes(action.reclaimed_bytes)}"
        )
        for removed in action.removed_paths:
            summary_lines.append(f"  - {removed}")

    if pruned_worktrees:
        summary_lines.append(f"{prefix}ran `git worktree prune`")

    if actions:
        verb = "would reclaim" if args.dry_run else "reclaimed"
        summary_lines.append(
            f"{prefix}{verb} {format_bytes(total_bytes)} across {len(actions)} worktree(s)."
        )
    elif not args.from_hook and not args.background_worker:
        summary_lines.append(f"{prefix}no orphaned worktree build artifacts found.")

    if args.background_worker or (args.from_hook and foreground_env):
        if actions or pruned_worktrees:
            append_bounded_log(common_dir / "folio-worktree-cleanup.log", summary_lines)
    else:
        for line in summary_lines:
            print(line)

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
