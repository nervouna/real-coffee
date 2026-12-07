#!/usr/bin/env python3
import argparse
import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import sys


PROTECTED_BRANCHES = {"main", "master"}
ISOLATION_BRANCH_PREFIX = "worktree-agent-"
LOCK_PID_PATTERN = re.compile(r"\(pid (\d+)[ )]")


def is_under(path: pathlib.Path, parent: pathlib.Path) -> bool:
    return path != parent and path.is_relative_to(parent)


def overlaps_registered(path: pathlib.Path, registered: set[pathlib.Path]) -> bool:
    return any(path == reg or is_under(path, reg) or is_under(reg, path) for reg in registered)


DEFAULT_LSREGISTER = (
    "/System/Library/Frameworks/CoreServices.framework/Frameworks/"
    "LaunchServices.framework/Support/lsregister"
)


def find_apps(root: pathlib.Path) -> list[pathlib.Path]:
    apps: list[pathlib.Path] = []
    for current, dirs, _files in os.walk(root, followlinks=False):
        for name in dirs:
            if name.endswith(".app"):
                apps.append(pathlib.Path(current) / name)
    return sorted(apps)


def unregister_apps(root: pathlib.Path) -> list[str]:
    lsregister = os.environ.get("LSREGISTER", DEFAULT_LSREGISTER)
    if not os.path.isfile(lsregister) or not root.is_dir():
        return []
    unregistered: list[str] = []
    for app in find_apps(root):
        try:
            res = subprocess.run(
                [lsregister, "-u", str(app)],
                capture_output=True,
                text=True,
                check=False,
                timeout=30,
            )
        except (OSError, subprocess.SubprocessError):
            continue
        if res.returncode == 0:
            unregistered.append(str(app))
    return unregistered


def dir_size(path: pathlib.Path) -> int:
    total = 0
    stack = [path]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    try:
                        if entry.is_symlink():
                            total += entry.stat(follow_symlinks=False).st_size
                        elif entry.is_dir(follow_symlinks=False):
                            stack.append(pathlib.Path(entry.path))
                        else:
                            total += entry.stat(follow_symlinks=False).st_size
                    except OSError:
                        continue
        except OSError:
            continue
    return total


def run_git(repo: pathlib.Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def parse_worktree_list(repo: pathlib.Path) -> list[dict[str, object]]:
    res = run_git(repo, "worktree", "list", "--porcelain")
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "git worktree list failed")

    entries: list[dict[str, object]] = []
    current: dict[str, object] | None = None

    for raw_line in res.stdout.splitlines():
        line = raw_line.strip()
        if not line:
            if current is not None:
                entries.append(current)
                current = None
            continue
        if line.startswith("worktree "):
            if current is not None:
                entries.append(current)
            wt_raw = raw_line[len("worktree ") :]
            current = {
                "path": pathlib.Path(os.path.realpath(wt_raw)),
                "head": None,
                "branch": None,
                "locked": False,
                "lock_reason": "",
                "prunable": False,
                "bare": False,
            }
        elif current is not None:
            if line.startswith("HEAD "):
                current["head"] = line[len("HEAD ") :]
            elif line.startswith("branch "):
                ref = line[len("branch ") :]
                if ref.startswith("refs/heads/"):
                    current["branch"] = ref[len("refs/heads/") :]
                else:
                    current["branch"] = ref
            elif line == "locked" or line.startswith("locked "):
                current["locked"] = True
                current["lock_reason"] = line[len("locked") :].strip()
            elif line == "prunable" or line.startswith("prunable "):
                current["prunable"] = True
            elif line == "bare":
                current["bare"] = True

    if current is not None:
        entries.append(current)

    return entries


def lock_pid(reason: str) -> int | None:
    match = LOCK_PID_PATTERN.search(reason)
    if match is None:
        return None
    pid = int(match.group(1))
    return pid if pid > 0 else None


def pid_is_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    return True


def lock_is_stale(reason: str) -> bool:
    pid = lock_pid(reason)
    return pid is not None and not pid_is_alive(pid)


def list_active_cwds() -> tuple[bool, list[pathlib.Path]]:
    if sys.platform == "darwin":
        try:
            res = subprocess.run(
                ["lsof", "-a", "-d", "cwd", "-F", "n"],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
        except (OSError, subprocess.SubprocessError):
            return (False, [])

        if res.returncode not in (0, 1):
            return (False, [])

        cwds: list[pathlib.Path] = []
        for line in res.stdout.splitlines():
            if line.startswith("n") and len(line) > 1:
                try:
                    cwds.append(pathlib.Path(os.path.realpath(line[1:])))
                except OSError:
                    continue

        if res.returncode == 1 and not cwds and res.stderr.strip():
            return (False, [])

        return (True, cwds)

    if sys.platform.startswith("linux"):
        try:
            proc_entries = os.listdir("/proc")
        except OSError:
            return (False, [])

        cwds = []
        for name in proc_entries:
            if not name.isdigit():
                continue
            try:
                target = os.readlink(f"/proc/{name}/cwd")
                cwds.append(pathlib.Path(os.path.realpath(target)))
            except OSError:
                continue
        return (True, cwds)

    return (False, [])


def has_active_cwd(target_dir: pathlib.Path, active_cwds: list[pathlib.Path]) -> bool:
    for cwd in active_cwds:
        if cwd == target_dir or is_under(cwd, target_dir):
            return True
    return False


def is_ancestor(repo: pathlib.Path, commit: str, ancestor_of: str) -> bool:
    verify = run_git(repo, "rev-parse", "--verify", "--quiet", ancestor_of)
    if verify.returncode != 0:
        return False
    res = run_git(repo, "merge-base", "--is-ancestor", commit, ancestor_of)
    return res.returncode == 0


def run_gh_json_list(repo: pathlib.Path, *args: str) -> list[object]:
    try:
        res = subprocess.run(
            ["gh", *args],
            cwd=str(repo),
            capture_output=True,
            text=True,
            check=False,
            timeout=15,
        )
    except (OSError, subprocess.SubprocessError):
        return []

    if res.returncode != 0:
        return []

    try:
        payload = json.loads(res.stdout)
    except json.JSONDecodeError:
        return []

    return payload if isinstance(payload, list) else []


def query_merged_pr_heads(repo: pathlib.Path, branch: str) -> list[str]:
    payload = run_gh_json_list(
        repo, "pr", "list", "--state", "merged", "--head", branch, "--json", "headRefOid"
    )
    heads: list[str] = []
    for item in payload:
        if isinstance(item, dict):
            oid = item.get("headRefOid")
            if isinstance(oid, str) and oid:
                heads.append(oid)
    return heads


def query_merged_pr_heads_for_commit(
    repo: pathlib.Path, commit: str, base_branch: str
) -> list[str]:
    payload = run_gh_json_list(repo, "api", f"repos/{{owner}}/{{repo}}/commits/{commit}/pulls")
    heads: list[str] = []
    for item in payload:
        if not isinstance(item, dict) or not item.get("merged_at"):
            continue
        base = item.get("base")
        head = item.get("head")
        if not isinstance(base, dict) or base.get("ref") != base_branch:
            continue
        if not isinstance(head, dict):
            continue
        sha = head.get("sha")
        if isinstance(sha, str) and sha:
            heads.append(sha)
    return heads


def base_branch_name(repo: pathlib.Path, base_ref: str) -> str:
    name = base_ref.removeprefix("refs/remotes/").removeprefix("refs/heads/")
    remote, sep, rest = name.partition("/")
    remotes = run_git(repo, "remote").stdout.split()
    return rest if sep and remote in remotes else name


def is_worktree_merged(
    repo: pathlib.Path,
    wt_head: str,
    branch: str | None,
    base_ref: str,
    offline: bool,
) -> bool:
    if is_ancestor(repo, wt_head, base_ref):
        return True

    if offline:
        return False

    pr_heads = (
        query_merged_pr_heads(repo, branch)
        if branch
        else query_merged_pr_heads_for_commit(repo, wt_head, base_branch_name(repo, base_ref))
    )
    for pr_head in pr_heads:
        if wt_head == pr_head or is_ancestor(repo, wt_head, pr_head):
            return True

    return False


def find_derived_data_plist(entry: pathlib.Path) -> pathlib.Path | None:
    lower = entry / "info.plist"
    if lower.is_file():
        return lower
    upper = entry / "Info.plist"
    if upper.is_file():
        return upper
    return None


def remove_orphan_isolation_branches(
    repo: pathlib.Path,
    base_ref: str,
    dry_run: bool,
    removed_paths: set[pathlib.Path],
    already_removed: set[str],
) -> list[str]:
    remaining = [
        entry
        for entry in parse_worktree_list(repo)
        if pathlib.Path(str(entry["path"])) not in removed_paths
    ]
    checked_out = {str(entry["branch"]) for entry in remaining if isinstance(entry["branch"], str)}
    checked_out |= {
        f"worktree-{pathlib.Path(str(entry['path'])).name}"
        for entry in remaining
        if pathlib.Path(str(entry["path"])).name.startswith("agent-")
    }
    listing = run_git(
        repo,
        "for-each-ref",
        "--format=%(refname:short) %(objectname)",
        f"refs/heads/{ISOLATION_BRANCH_PREFIX}*",
    )
    if listing.returncode != 0:
        return []

    deleted: list[str] = []
    for line in listing.stdout.splitlines():
        name, _, oid = line.partition(" ")
        if not name.startswith(ISOLATION_BRANCH_PREFIX) or not oid:
            continue
        if name in already_removed or name in checked_out:
            continue
        if not is_ancestor(repo, oid, base_ref):
            continue
        if not dry_run and run_git(repo, "branch", "-D", "--", name).returncode != 0:
            continue
        deleted.append(name)
    return deleted


def cleanup(
    repo: pathlib.Path,
    worktree_dir: pathlib.Path,
    derived_data_dir: pathlib.Path,
    base_ref: str,
    dry_run: bool,
    offline: bool,
    agent_worktree_dir: pathlib.Path | None = None,
) -> dict[str, object]:
    repo_real = pathlib.Path(os.path.realpath(repo))
    worktree_dir_real = pathlib.Path(os.path.realpath(worktree_dir))
    agent_dir_real = pathlib.Path(
        os.path.realpath(agent_worktree_dir or repo_real / ".claude" / "worktrees")
    )
    derived_data_real = pathlib.Path(os.path.realpath(derived_data_dir))

    worktrees = parse_worktree_list(repo_real)
    if not worktrees:
        raise RuntimeError("no git worktrees found")

    main_checkout = pathlib.Path(str(worktrees[0]["path"]))
    registered_paths = {pathlib.Path(str(entry["path"])) for entry in worktrees}

    cwd_ok, active_cwds = list_active_cwds()

    removed_worktrees: list[str] = []
    removed_branches: list[str] = []
    removed_derived_data: list[str] = []
    skipped_worktrees: list[dict[str, str]] = []
    reclaimed_bytes = 0

    for entry in worktrees[1:]:
        wt_path = pathlib.Path(str(entry["path"]))
        branch = entry["branch"] if isinstance(entry["branch"], str) else None
        wt_head = entry["head"] if isinstance(entry["head"], str) else None

        if wt_path == main_checkout:
            continue

        if bool(entry["prunable"]) or not wt_path.exists():
            continue

        if not (is_under(wt_path, worktree_dir_real) or is_under(wt_path, agent_dir_real)):
            skipped_worktrees.append({"path": str(wt_path), "reason": "outside worktree-dir"})
            continue

        if branch in PROTECTED_BRANCHES:
            skipped_worktrees.append({"path": str(wt_path), "reason": "protected branch"})
            continue

        stale_lock = False
        if bool(entry["locked"]):
            if not lock_is_stale(str(entry["lock_reason"])):
                skipped_worktrees.append({"path": str(wt_path), "reason": "locked worktree"})
                continue
            stale_lock = True

        if not cwd_ok:
            skipped_worktrees.append({"path": str(wt_path), "reason": "process check failed"})
            continue

        if has_active_cwd(wt_path, active_cwds):
            skipped_worktrees.append({"path": str(wt_path), "reason": "active process"})
            continue

        status_res = run_git(wt_path, "status", "--porcelain")
        if status_res.returncode != 0 or status_res.stdout.strip():
            skipped_worktrees.append({"path": str(wt_path), "reason": "uncommitted changes"})
            continue

        if not wt_head:
            skipped_worktrees.append({"path": str(wt_path), "reason": "missing HEAD"})
            continue

        if not is_worktree_merged(repo_real, wt_head, branch, base_ref, offline):
            skipped_worktrees.append({"path": str(wt_path), "reason": "unmerged commits"})
            continue

        wt_size = dir_size(wt_path)
        if dry_run:
            removed_worktrees.append(str(wt_path))
            reclaimed_bytes += wt_size
            if branch and branch not in PROTECTED_BRANCHES:
                removed_branches.append(branch)
        else:
            unregister_apps(wt_path / "build" / "DerivedData")
            if stale_lock:
                unlock_res = run_git(repo_real, "worktree", "unlock", str(wt_path))
                if unlock_res.returncode != 0:
                    skipped_worktrees.append({"path": str(wt_path), "reason": "locked worktree"})
                    continue
            rm_res = run_git(repo_real, "worktree", "remove", "--", str(wt_path))
            if rm_res.returncode != 0:
                skipped_worktrees.append(
                    {"path": str(wt_path), "reason": "git worktree remove failed"}
                )
                continue
            removed_worktrees.append(str(wt_path))
            reclaimed_bytes += wt_size
            if branch and branch not in PROTECTED_BRANCHES:
                br_res = run_git(repo_real, "branch", "-D", "--", branch)
                if br_res.returncode == 0:
                    removed_branches.append(branch)

    if not dry_run:
        run_git(repo_real, "worktree", "prune")

    removed_branches.extend(
        remove_orphan_isolation_branches(
            repo_real,
            base_ref,
            dry_run,
            {pathlib.Path(p) for p in removed_worktrees},
            set(removed_branches),
        )
    )

    if worktree_dir_real.is_dir():
        for child in sorted(worktree_dir_real.iterdir()):
            if child.is_symlink() or not child.is_dir():
                continue
            child_real = pathlib.Path(os.path.realpath(child))
            if child_real in registered_paths:
                continue
            if overlaps_registered(child_real, registered_paths):
                skipped_worktrees.append({"path": str(child_real), "reason": "registered worktree"})
                continue
            if not cwd_ok:
                skipped_worktrees.append({"path": str(child_real), "reason": "process check failed"})
                continue
            if has_active_cwd(child_real, active_cwds):
                skipped_worktrees.append({"path": str(child_real), "reason": "active process"})
                continue

            git_check = run_git(child_real, "rev-parse", "--is-inside-work-tree")
            if git_check.returncode == 0:
                st_res = run_git(child_real, "status", "--porcelain")
                if st_res.returncode != 0 or st_res.stdout.strip():
                    skipped_worktrees.append(
                        {"path": str(child_real), "reason": "uncommitted changes"}
                    )
                    continue
                unpushed = run_git(child_real, "log", "--all", "--not", "--remotes", "--oneline", "-n", "1")
                if unpushed.returncode != 0 or unpushed.stdout.strip():
                    skipped_worktrees.append(
                        {"path": str(child_real), "reason": "unpushed commits"}
                    )
                    continue
            elif (child_real / ".git").is_dir():
                skipped_worktrees.append(
                    {"path": str(child_real), "reason": "unverified git repository"}
                )
                continue
            elif os.path.lexists(child_real / ".git"):
                skipped_worktrees.append({"path": str(child_real), "reason": "missing git metadata"})
                continue

            remnant_size = dir_size(child_real)
            if not dry_run:
                unregister_apps(child_real / "build" / "DerivedData")
                shutil.rmtree(child_real)
            removed_worktrees.append(str(child_real))
            reclaimed_bytes += remnant_size

    if derived_data_real.is_dir():
        removed_wt_paths = {pathlib.Path(p) for p in removed_worktrees}
        for entry in sorted(derived_data_real.iterdir()):
            if entry.is_symlink() or not entry.is_dir():
                continue
            if not (entry.name.startswith("RealCoffee-") or entry.name.startswith("RealCoffeeKit-")):
                continue
            plist_path = find_derived_data_plist(entry)
            if plist_path is None:
                continue
            try:
                with plist_path.open("rb") as fh:
                    plist_data = plistlib.load(fh)
            except Exception:
                continue
            if not isinstance(plist_data, dict):
                continue
            raw_ws = plist_data.get("WorkspacePath")
            if not isinstance(raw_ws, str) or not raw_ws:
                continue

            ws_real = pathlib.Path(os.path.realpath(raw_ws))
            root_dir = next(
                (d for d in (worktree_dir_real, agent_dir_real) if is_under(ws_real, d)),
                None,
            )
            if root_dir is None:
                continue
            if root_dir != agent_dir_real and (
                ws_real == main_checkout or is_under(ws_real, main_checkout)
            ):
                continue

            wt_entry_root = root_dir / ws_real.relative_to(root_dir).parts[0]
            if dry_run:
                ws_gone = (not ws_real.exists() and not wt_entry_root.exists()) or any(
                    wt_entry_root == wt or ws_real == wt or is_under(ws_real, wt)
                    for wt in removed_wt_paths
                )
            else:
                ws_gone = not ws_real.exists() and not wt_entry_root.exists()

            if not ws_gone:
                continue

            dd_size = dir_size(entry)
            if not dry_run:
                unregister_apps(entry)
                shutil.rmtree(entry)
            removed_derived_data.append(str(entry))
            reclaimed_bytes += dd_size

    return {
        "dryRun": dry_run,
        "removedWorktrees": removed_worktrees,
        "removedBranches": removed_branches,
        "removedDerivedData": removed_derived_data,
        "skippedWorktrees": skipped_worktrees,
        "reclaimedBytes": reclaimed_bytes,
    }


def resolve_default_repo() -> pathlib.Path:
    script_repo = pathlib.Path(__file__).resolve().parent.parent
    try:
        worktrees = parse_worktree_list(script_repo)
        if worktrees:
            return pathlib.Path(str(worktrees[0]["path"]))
    except RuntimeError:
        pass
    return script_repo


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Clean up merged git worktrees and orphaned Xcode DerivedData."
    )
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--repo")
    parser.add_argument("--worktree-dir")
    parser.add_argument(
        "--derived-data-dir",
        default="~/Library/Developer/Xcode/DerivedData",
    )
    parser.add_argument("--base-ref", default="origin/main")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--unregister-apps", metavar="DIR")

    args = parser.parse_args(argv)

    if args.unregister_apps:
        unregister_apps(pathlib.Path(os.path.realpath(os.path.expanduser(args.unregister_apps))))
        return 0

    repo = (
        pathlib.Path(os.path.realpath(os.path.expanduser(args.repo)))
        if args.repo
        else resolve_default_repo()
    )
    worktree_dir = (
        pathlib.Path(os.path.realpath(os.path.expanduser(args.worktree_dir)))
        if args.worktree_dir
        else repo.parent / f"{repo.name}-worktrees"
    )
    derived_data_dir = pathlib.Path(os.path.expanduser(args.derived_data_dir))

    summary = cleanup(
        repo=repo,
        worktree_dir=worktree_dir,
        derived_data_dir=derived_data_dir,
        base_ref=args.base_ref,
        dry_run=args.dry_run,
        offline=args.offline,
    )
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
