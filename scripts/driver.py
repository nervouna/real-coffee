#!/usr/bin/env python3
import argparse
import contextlib
import datetime
import fcntl
import json
import os
import pathlib
import re
import secrets
import subprocess
import sys
import tempfile
from collections.abc import Iterator

import cleanup_worktrees

TRACKING_ISSUE = "170"
PAUSED_LABEL = "paused"
LOCK_MAX_AGE = datetime.timedelta(minutes=90)
STALL_AGE = datetime.timedelta(minutes=90)
PR_LIST_LIMIT = "1000"
STATE_DIR_NAME = "real-coffee-dev"
GH_TIMEOUT_SECONDS = 30
SPEC_AUTHOR = "nervouna"
REQUIRED_SECTIONS = ("Goal", "Context", "Scope", "Out of scope", "Acceptance")
ITEM_LIMITS = {"Scope": 4, "Acceptance": 6}
HEADING = re.compile(r"^##[ \t]+(.*?)[ \t]*$")
TOP_ITEM = re.compile(r"^\d+[.)][ \t]")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")


class LockError(Exception):
    pass


def state_dir() -> pathlib.Path:
    base = os.environ.get("XDG_STATE_HOME") or str(pathlib.Path.home() / ".local" / "state")
    return pathlib.Path(base) / STATE_DIR_NAME


@contextlib.contextmanager
def guarded() -> Iterator[pathlib.Path]:
    directory = state_dir()
    try:
        directory.mkdir(parents=True, exist_ok=True)
        fd = os.open(directory / "guard", os.O_RDWR | os.O_CREAT, 0o600)
    except OSError as exc:
        raise LockError(str(exc)) from exc
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield directory / "lock"
    finally:
        os.close(fd)


def read_lock(path: pathlib.Path) -> tuple[str, str, datetime.datetime] | None:
    try:
        raw = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise LockError(str(exc)) from exc
    try:
        payload = json.loads(raw)
        task = payload["task"]
        token = payload["token"]
        started = datetime.datetime.fromisoformat(payload["started_at"])
    except (ValueError, KeyError, TypeError) as exc:
        raise LockError(f"unreadable lock: {exc}") from exc
    if not isinstance(task, str) or not isinstance(token, str) or not token or started.tzinfo is None:
        raise LockError("unreadable lock")
    return task, token, started


def write_lock(path: pathlib.Path, task: str) -> str:
    started = datetime.datetime.now(datetime.timezone.utc).isoformat()
    token = secrets.token_hex(16)
    temp = path.with_name(f"lock.{os.getpid()}.tmp")
    try:
        temp.write_text(
            json.dumps({"task": task, "token": token, "started_at": started}), encoding="utf-8"
        )
        os.replace(temp, path)
    except OSError as exc:
        raise LockError(str(exc)) from exc
    return token


def run_gh(repo: pathlib.Path, *args: str) -> object:
    res = subprocess.run(
        ["gh", *args],
        cwd=str(repo),
        capture_output=True,
        text=True,
        check=False,
        timeout=GH_TIMEOUT_SECONDS,
    )
    if res.returncode != 0:
        raise RuntimeError(res.stderr.strip() or "gh failed")
    return json.loads(res.stdout)


def tracking_labels(repo: pathlib.Path) -> set[str]:
    payload = run_gh(repo, "issue", "view", TRACKING_ISSUE, "--json", "labels")
    if not isinstance(payload, dict) or not isinstance(payload.get("labels"), list):
        raise RuntimeError("unexpected labels payload")
    names = set()
    for label in payload["labels"]:
        if not isinstance(label, dict) or not isinstance(label.get("name"), str):
            raise RuntimeError("unexpected label entry")
        names.add(label["name"])
    return names


def main_checkout_state(repo: pathlib.Path) -> str:
    try:
        main_path = pathlib.Path(str(cleanup_worktrees.parse_worktree_list(repo)[0]["path"]))
    except (RuntimeError, IndexError):
        return "dirty"
    branch = cleanup_worktrees.run_git(main_path, "branch", "--show-current")
    if branch.returncode != 0 or branch.stdout.strip() != "main":
        return "other_branch"
    status = cleanup_worktrees.run_git(main_path, "status", "--porcelain")
    if status.returncode != 0 or status.stdout.strip():
        return "dirty"
    return "clean"


def main_ci(repo: pathlib.Path) -> dict[str, str | None] | None:
    try:
        payload = run_gh(repo, "api", "repos/{owner}/{repo}/commits/main/check-runs?per_page=100")
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError):
        return None
    if not isinstance(payload, dict) or not isinstance(payload.get("check_runs"), list):
        return None
    return {
        run["name"]: run.get("conclusion")
        for run in payload["check_runs"]
        if isinstance(run, dict) and isinstance(run.get("name"), str)
    }


def worktree_created(admin_dir: pathlib.Path) -> datetime.datetime:
    info = admin_dir.stat()
    stamp = getattr(info, "st_birthtime", info.st_mtime)
    return datetime.datetime.fromtimestamp(stamp, datetime.timezone.utc)


def pr_branches(repo: pathlib.Path) -> set[str]:
    payload = run_gh(
        repo, "pr", "list", "--state", "all", "--limit", PR_LIST_LIMIT, "--json", "headRefName"
    )
    if not isinstance(payload, list):
        raise RuntimeError("unexpected pr list payload")
    names = set()
    for entry in payload:
        if not isinstance(entry, dict) or not isinstance(entry.get("headRefName"), str):
            raise RuntimeError("unexpected pr entry")
        names.add(entry["headRefName"])
    return names


def stalled_dispatches(
    repo: pathlib.Path, now: datetime.datetime
) -> list[dict[str, object]] | None:
    try:
        worktrees = cleanup_worktrees.parse_worktree_list(repo)[1:]
        with_pr = pr_branches(repo)
        stalled: list[dict[str, object]] = []
        for entry in worktrees:
            path = pathlib.Path(str(entry["path"]))
            branch = entry["branch"]
            if entry["prunable"] or not path.is_dir() or branch in with_pr:
                continue
            git_dir = cleanup_worktrees.run_git(path, "rev-parse", "--absolute-git-dir")
            if git_dir.returncode != 0:
                continue
            age = now - worktree_created(pathlib.Path(git_dir.stdout.strip()))
            if age <= STALL_AGE:
                continue
            last = cleanup_worktrees.run_git(path, "log", "-1", "--format=%cI")
            stalled.append(
                {
                    "path": str(path),
                    "branch": branch,
                    "age_minutes": int(age.total_seconds() // 60),
                    "last_commit": last.stdout.strip() if last.returncode == 0 else None,
                }
            )
        return stalled
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError):
        return None


def acquire(task: str, shared: bool, now: datetime.datetime) -> dict[str, object]:
    with guarded() as path:
        held = read_lock(path)
        if held is not None and now - held[2] < LOCK_MAX_AGE:
            if shared:
                return {"go": True, "reason": "ok", "shared": True}
            return {"go": False, "reason": "locked", "holder": held[0]}
        token = write_lock(path, task)
        outcome: dict[str, object] = {"go": True, "reason": "ok", "token": token}
        if held is not None:
            outcome["stale_lock_replaced"] = True
            outcome["stale_lock"] = {"task": held[0], "started_at": held[2].isoformat()}
        return outcome


def report_stale_lock(repo: pathlib.Path, stale: dict[str, str]) -> bool:
    body = (
        f"Replaced a stale run lock: task `{stale['task']}` started at {stale['started_at']} "
        f"and held it for more than {int(LOCK_MAX_AGE.total_seconds() // 60)} minutes."
    )
    try:
        with tempfile.TemporaryDirectory() as directory:
            body_file = pathlib.Path(directory) / "comment.md"
            body_file.write_text(body, encoding="utf-8")
            res = subprocess.run(
                ["gh", "issue", "comment", TRACKING_ISSUE, "--body-file", str(body_file)],
                cwd=str(repo),
                capture_output=True,
                text=True,
                check=False,
                timeout=GH_TIMEOUT_SECONDS,
            )
    except (OSError, subprocess.SubprocessError):
        return False
    return res.returncode == 0


def preflight(repo: pathlib.Path, task: str, shared: bool) -> tuple[int, dict[str, object]]:
    try:
        paused = PAUSED_LABEL in tracking_labels(repo)
        detail = ""
    except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as exc:
        paused = True
        detail = str(exc)
    if paused:
        return 1, {"reason": "paused", "detail": detail}
    try:
        outcome = acquire(task, shared, datetime.datetime.now(datetime.timezone.utc))
    except LockError as exc:
        return 1, {"reason": "lock_error", "detail": str(exc)}
    if not outcome["go"]:
        return 1, {key: value for key, value in outcome.items() if key != "go"}
    report = {key: value for key, value in outcome.items() if key != "go"}
    report["shared"] = bool(shared and outcome.get("shared"))
    stale = outcome.get("stale_lock")
    if isinstance(stale, dict):
        report["stale_reported"] = report_stale_lock(repo, stale)
    report["main_checkout"] = main_checkout_state(repo)
    checks = main_ci(repo)
    report["main_ci"] = checks
    report["main_red"] = bool(checks) and "failure" in checks.values()
    stalled = stalled_dispatches(repo, datetime.datetime.now(datetime.timezone.utc))
    report["stalled_dispatches"] = stalled
    report["stalled"] = bool(stalled)
    return 0, report


def finish(task: str, token: str) -> tuple[int, dict[str, object]]:
    try:
        with guarded() as path:
            held = read_lock(path)
            if held is None:
                return 1, {"reason": "no_lock"}
            if held[0] != task or not secrets.compare_digest(held[1], token):
                return 1, {"reason": "not_holder", "holder": held[0]}
            path.unlink()
    except (LockError, OSError) as exc:
        return 1, {"reason": "lock_error", "detail": str(exc)}
    return 0, {"reason": "released"}


def section_items(body: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    current: str | None = None
    fence: str | None = None
    for line in body.splitlines():
        marker = FENCE.match(line)
        if marker:
            run, rest = marker.group(1), marker.group(2)
            if fence is None:
                if run[0] != "`" or "`" not in rest:
                    fence = run
                continue
            if run[0] == fence[0] and len(run) >= len(fence) and not rest.strip():
                fence = None
                continue
        if fence is not None:
            continue
        heading = HEADING.match(line)
        if heading:
            current = heading.group(1).casefold()
            counts.setdefault(current, 0)
        elif current is not None and TOP_ITEM.match(line):
            counts[current] += 1
    return counts


def spec_check(repo: pathlib.Path, issue: str) -> tuple[int, dict[str, object]]:
    try:
        payload = run_gh(repo, "issue", "view", issue, "--json", "body,author")
        if not isinstance(payload, dict):
            raise RuntimeError("unexpected issue payload")
        body = payload["body"]
        author = payload["author"]["login"]
        if not isinstance(body, str) or not isinstance(author, str):
            raise RuntimeError("unexpected issue payload")
    except (RuntimeError, ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as exc:
        return 1, {"reason": "gh_error", "detail": str(exc)}
    counts = section_items(body)
    report: dict[str, object] = {
        "issue": issue,
        "author": author,
        "body_length": len(body),
        "scope_items": counts.get("scope", 0),
        "acceptance_items": counts.get("acceptance", 0),
    }
    missing = [name for name in REQUIRED_SECTIONS if name.casefold() not in counts]
    over = [name for name, limit in ITEM_LIMITS.items() if counts.get(name.casefold(), 0) > limit]
    if author != SPEC_AUTHOR:
        report["reason"] = "wrong_author"
    elif missing:
        report["reason"] = "missing_section"
    elif over:
        report["reason"] = "oversized"
    else:
        report["reason"] = "ok"
        return 0, report
    report["missing_sections"] = missing
    report["over_limit"] = over
    return 1, report


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Unattended-run preflight and finish.")
    parser.add_argument("--repo")
    sub = parser.add_subparsers(dest="command", required=True)
    pre = sub.add_parser("preflight")
    pre.add_argument("--task", required=True)
    pre.add_argument("--shared", action="store_true")
    fin = sub.add_parser("finish")
    fin.add_argument("--task", required=True)
    fin.add_argument("--token", required=True)
    spec = sub.add_parser("spec-check")
    spec.add_argument("--issue", required=True)
    for child in (pre, fin, spec):
        child.add_argument("--repo", default=argparse.SUPPRESS)
    args = parser.parse_args(argv)

    repo = (
        pathlib.Path(os.path.realpath(os.path.expanduser(args.repo)))
        if args.repo
        else cleanup_worktrees.resolve_default_repo()
    )
    if args.command == "preflight":
        code, report = preflight(repo, args.task, args.shared)
    elif args.command == "spec-check":
        code, report = spec_check(repo, args.issue)
    else:
        code, report = finish(args.task, args.token)
    print(json.dumps(report, indent=2))
    return code


if __name__ == "__main__":
    sys.exit(main())
