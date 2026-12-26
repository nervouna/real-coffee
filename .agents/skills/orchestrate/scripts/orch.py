#!/usr/bin/env python3
"""Mechanical steps of the orchestrate workflow, one subcommand each.

The agent passes parameters; the script reads and writes GitHub and git, so tables, markers
and multi-line bodies are never typed by hand or passed through a shell. Every subcommand
prints one JSON object. Needs Python 3.9+, git and an authenticated gh; standard library only.
"""

import argparse
import calendar
import datetime
import json
import os
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
SKILL_DIR = os.path.dirname(SCRIPT_DIR)
sys.path.insert(0, SCRIPT_DIR)

import usage  # noqa: E402  (sibling script)

CODEX_BOT = "chatgpt-codex-connector[bot]"
QUICK_TIMEOUT = 30
LONG_TIMEOUT = 300
# Seconds to wait before each further attempt of a gh call that failed on the network.
# ORCH_GH_RETRY_DELAYS overrides it ("0,0" in tests, "" for no retry).
GH_RETRY_DELAYS = (2, 5, 10, 20, 30)
# gh errors that say the connection failed, not that GitHub refused the request.
TRANSIENT_GH_ERROR = re.compile(
    r"TLS handshake timeout|connection reset by peer|connection refused|broken pipe|i/o timeout"
    r'|": (?:unexpected )?EOF\b|timeout awaiting response headers|context deadline exceeded'
    r"|no such host|temporary failure in name resolution|network is unreachable"
    r"|server closed idle connection|HTTP 50[234]\b",
    re.I,
)
PROTECTED_BRANCHES = ("main", "master")
DELIVERY_HEADER = [
    "Implementer model",
    "Implementer tokens",
    "Rework rounds",
    "Dispatch to merge",
    "Defects found in review",
    "Defects found in acceptance",
    "Orchestrator tokens",
]
# Tables written before the orchestrator column existed still fill their six cells.
LEGACY_DELIVERY_COLUMNS = 6
VERDICTS = ("accepted", "changes-requested", "on-hold")
# Regenerable build output that cleanup deletes from a merged worktree it has to keep because a
# running process holds its lock, and only where git ignores the directory and tracks nothing in it.
BUILD_OUTPUT_DIRS = ("target", "build", ".build", "DerivedData", "node_modules", ".gradle")
# A lock that names its owner, as Claude Code writes for Agent worktrees:
# "claude agent agent-<id> (pid 78731 start Sat Dec  5 21:44:28 2026)", the start in UTC.
LOCK_OWNER = re.compile(r"\(pid (\d+) start ([^)]+)\)")
LOCK_START_FORMAT = "%a %b %d %H:%M:%S %Y"
# A pid whose process started further than this from the time in its lock is another process.
LOCK_START_TOLERANCE = 60
# Checked in at the root of the main checkout; declares the project's own post-merge cleanup:
# {"postMergeCleanup": ["./scripts/cleanup-worktrees.sh"]}
PROJECT_CONFIG = ".orchestrate.json"


class OrchError(Exception):
    pass


# --- processes -------------------------------------------------------------------------------


def run(cmd, cwd=None, timeout=QUICK_TIMEOUT, check=True, env=None):
    """Run without a shell in its own process group; a timeout stops the whole group, so a
    descendant holding the output pipes cannot keep the call waiting."""
    posix = os.name == "posix"
    try:
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            start_new_session=posix,
        )
    except FileNotFoundError:
        raise OrchError(f"{cmd[0]} is not installed or not on PATH")
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        stop_group(proc, signal.SIGTERM if posix else None)
        try:
            proc.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            stop_group(proc, signal.SIGKILL if posix else None)
            proc.communicate()
        raise OrchError(f"{' '.join(cmd[:3])} timed out after {timeout}s")
    result = subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)
    if check and result.returncode != 0:
        reason = (stderr or stdout).strip() or f"exit {result.returncode}"
        raise OrchError(f"{' '.join(cmd[:3])}: {reason[-1500:]}")
    return result


def stop_group(proc, sig):
    try:
        if sig is not None:
            os.killpg(proc.pid, sig)
        else:
            proc.kill()
    except (ProcessLookupError, PermissionError):
        pass


def git(args, cwd, timeout=QUICK_TIMEOUT, check=True):
    return run(["git"] + args, cwd=cwd, timeout=timeout, check=check)


def gh_retry_delays():
    raw = os.environ.get("ORCH_GH_RETRY_DELAYS")
    if raw is None:
        return GH_RETRY_DELAYS
    try:
        return tuple(float(part) for part in raw.split(",") if part.strip())
    except ValueError:
        raise OrchError(f'ORCH_GH_RETRY_DELAYS must be numbers separated by commas, got "{raw}"')


def gh(args, cwd, timeout=QUICK_TIMEOUT, check=True, settled=None):
    """Run gh, trying again after a network failure (TRANSIENT_GH_ERROR); any other failure is
    final at once. `settled` is for a call that must not take effect twice (a comment, a merge):
    a failed connection does not say whether GitHub got the request, so before each further
    attempt it is asked whether the change is already there, and True ends the call as done."""
    cmd = ["gh"] + args
    delays = gh_retry_delays()
    attempts = 0
    while True:
        result = run(cmd, cwd=cwd, timeout=timeout, check=False)
        attempts += 1
        if result.returncode == 0:
            return result
        if not TRANSIENT_GH_ERROR.search(result.stderr or result.stdout) or attempts > len(delays):
            break
        time.sleep(delays[attempts - 1])
        if settled and settled():
            return subprocess.CompletedProcess(cmd, 0, "", "")
    if check:
        reason = (result.stderr or result.stdout).strip() or f"exit {result.returncode}"
        tried = f" (network failure, {attempts} attempts)" if attempts > 1 else ""
        raise OrchError(f"{' '.join(cmd[:3])}{tried}: {reason[-1500:]}")
    return result


def gh_json(args, cwd, timeout=QUICK_TIMEOUT):
    output = gh(args, cwd, timeout).stdout.strip()
    return json.loads(output) if output else None


def with_body_file(text, action):
    """Hand multi-line text to gh as a file, never as an argument."""
    handle = tempfile.NamedTemporaryFile("w", encoding="utf-8", suffix=".md", delete=False)
    try:
        handle.write(text)
        handle.close()
        return action(handle.name)
    finally:
        os.unlink(handle.name)


# --- repository ------------------------------------------------------------------------------


class LocalOnly:
    """For subcommands that need no GitHub access."""

    def __init__(self, cwd):
        self.cwd = cwd


class Repo:
    def __init__(self, selector, cwd):
        self.cwd = cwd
        args = ["repo", "view"] + ([selector] if selector else []) + [
            "--json", "nameWithOwner,url,defaultBranchRef,description",
        ]
        data = gh_json(args, cwd)
        self.name = data["nameWithOwner"]
        self.host = re.sub(r"^https?://", "", data["url"]).split("/", 1)[0]
        self.selector = f"{self.host}/{self.name}"
        self.default_branch = (data.get("defaultBranchRef") or {}).get("name") or "main"
        self.description = data.get("description") or ""

    def api(self, endpoint, method=None, paginate=False):
        args = ["api", "--hostname", self.host]
        if method:
            args += ["-X", method]
        if paginate:
            separator = "&" if "?" in endpoint else "?"
            args += ["--paginate", "--slurp", f"repos/{self.name}/{endpoint}{separator}per_page=100"]
            pages = gh_json(args, self.cwd) or []
            return [item for page in pages for item in page]
        args.append(f"repos/{self.name}/{endpoint}" if endpoint else f"repos/{self.name}")
        return gh_json(args, self.cwd)

    def pr(self, number, fields):
        return gh_json(["pr", "view", str(number), "--repo", self.selector, "--json", fields], self.cwd)


def full_sha(given, live):
    given = (given or "").strip().lower()
    if not re.fullmatch(r"[0-9a-f]{7,40}", given):
        raise OrchError(f'Invalid SHA "{given}"')
    if not live.lower().startswith(given):
        raise OrchError(f"PR head is {live}, not {given}; review and pass the current head")
    return live.lower()


def repo_root(cwd):
    return os.path.realpath(git(["rev-parse", "--show-toplevel"], cwd).stdout.strip())


def list_worktrees(cwd):
    entries = []
    current = None
    for line in git(["worktree", "list", "--porcelain"], cwd).stdout.splitlines() + [""]:
        line = line.strip()
        if not line:
            if current:
                current["is_main"] = not entries
                entries.append(current)
            current = None
        elif line.startswith("worktree "):
            current = {"path": os.path.realpath(line[9:]), "branch": None, "head": None,
                       "locked": None, "prunable": False}
        elif current is None:
            continue
        elif line.startswith("HEAD "):
            current["head"] = line[5:]
        elif line.startswith("branch refs/heads/"):
            current["branch"] = line[len("branch refs/heads/"):]
        elif line == "locked" or line.startswith("locked "):
            current["locked"] = line[6:].strip() or "locked"
        elif line == "prunable" or line.startswith("prunable "):
            current["prunable"] = True
    return entries


# --- delivery record -------------------------------------------------------------------------


def table_cells(line):
    inner = re.sub(r"^\||\|$", "", line.strip())
    return [cell.strip() for cell in re.split(r"(?<!\\)\|", inner)]


def escape_cell(value):
    return re.sub(r"\s+", " ", str(value).replace("|", "\\|")).strip()


def fill_delivery_record(body, values, overwrite=False):
    """Return (new_body, row) or (body, None) when there is no record table. Only the row
    changes; every other byte of the body, line endings included, is kept."""
    lines = body.splitlines(keepends=True)
    section = next(
        (i for i, line in enumerate(lines) if re.match(r"^##\s+Delivery record[ \t]*$", line.rstrip(), re.I)),
        None,
    )
    if section is None:
        return body, None
    for i in range(section + 1, len(lines) - 2):
        if re.match(r"^#{1,2}\s", lines[i]):
            break
        header = table_cells(lines[i])
        if header not in (DELIVERY_HEADER, DELIVERY_HEADER[:LEGACY_DELIVERY_COLUMNS]):
            continue
        rule = table_cells(lines[i + 1])
        row = lines[i + 2]
        if len(rule) != len(header) or not all(re.fullmatch(r":?-{3,}:?", c) for c in rule):
            continue
        cells = table_cells(row)
        if not row.lstrip().startswith("|") or len(cells) != len(header):
            continue
        updated = [
            escape_cell(new) if new is not None and (overwrite or not old) else old
            for old, new in zip(cells, values)
        ]
        ending = re.search(r"\r?\n$", row)
        lines[i + 2] = "| " + " | ".join(updated) + " |" + (ending.group(0) if ending else "")
        return "".join(lines), updated
    return body, None


DELIVERY_COMMENT = "<!-- Filled in by the orchestrator at merge with scripts/orch.py delivery-record. -->"


def rewrite_delivery_section(body, values):
    """Replace the Delivery record section (or append one) with a fresh table holding values."""
    newline = "\r\n" if "\r\n" in body else "\n"
    row = ["" if v is None else escape_cell(v) for v in values]
    section = newline.join([
        "## Delivery record", "", DELIVERY_COMMENT, "",
        "| " + " | ".join(DELIVERY_HEADER) + " |",
        "|" + "---|" * len(DELIVERY_HEADER),
        "| " + " | ".join(row) + " |",
        "",
    ])
    lines = body.splitlines(keepends=True)
    start = next(
        (i for i, line in enumerate(lines) if re.match(r"^##\s+Delivery record", line.rstrip(), re.I)),
        None,
    )
    if start is None:
        prefix = body if not body or body.endswith(("\n", "\r")) else body + newline
        return prefix + newline + section, row
    end = next((j for j in range(start + 1, len(lines)) if re.match(r"^#{1,2}\s", lines[j])), len(lines))
    rest = "".join(lines[end:])
    return "".join(lines[:start]) + section + (newline + rest if rest else ""), row


def format_seconds(seconds):
    seconds = int(round(max(0, seconds)))
    hours, rest = divmod(seconds, 3600)
    minutes, secs = divmod(rest, 60)
    if hours:
        return f"{hours}h {minutes:02d}m"
    if minutes:
        return f"{minutes}m {secs:02d}s"
    return f"{secs}s"


def parse_time(raw):
    return datetime.datetime.fromisoformat(raw.replace("Z", "+00:00"))


def collect_usage(targets, cwd=None, since=None, until=None):
    argv = (["--cwd", cwd] if cwd else []) + (["--since", since] if since else [])
    argv += (["--until", until] if until else []) + ["--"] + targets
    try:
        return usage.collect(usage.parse_args(argv))["aggregate"]
    except FileNotFoundError as error:
        raise OrchError(f"usage: {error}; pass the numbers yourself")
    except usage.UsageError as error:
        raise OrchError(f"usage: {error}")


def cmd_delivery_record(args, repo):
    pr = repo.pr(args.pr, "body,state,mergedAt")
    end = parse_time(pr["mergedAt"]) if pr.get("mergedAt") else datetime.datetime.now(datetime.timezone.utc)
    models = list(args.model or [])
    tokens = args.tokens
    tool_calls = args.tool_calls
    implementation = args.implementation_seconds
    if args.usage:
        aggregate = collect_usage(args.usage, cwd=args.usage_cwd)
        models = models or aggregate["models"]
        tokens = aggregate["total_tokens"] if tokens is None else tokens
        tool_calls = aggregate["tool_calls"] if tool_calls is None else tool_calls
        implementation = aggregate["duration_seconds"] if implementation is None else implementation

    token_cell = None
    if tokens is not None:
        token_cell = str(tokens) + (f" ({tool_calls} tool calls)" if tool_calls is not None else "")
    orchestrator_cell = None if args.orchestrator_tokens is None else str(args.orchestrator_tokens)
    if args.orchestrator_usage and orchestrator_cell is None:
        if not args.dispatched_at:
            raise OrchError("--orchestrator-usage counts from the dispatch: pass --dispatched-at too")
        orchestrator = collect_usage(args.orchestrator_usage, since=args.dispatched_at, until=end.isoformat())
        orchestrator_cell = f"{orchestrator['total_tokens']} ({orchestrator['turns']} turns)"
    dispatch_cell = args.dispatch_to_merge
    if dispatch_cell is None and args.dispatched_at:
        start = parse_time(args.dispatched_at)
        if start.tzinfo is None:
            start = start.astimezone()
        dispatch_cell = format_seconds((end - start).total_seconds())
        if implementation:
            dispatch_cell += f" ({format_seconds(implementation)} implementation)"
    values = [
        ", ".join(models) if models else None,
        token_cell,
        args.rework,
        dispatch_cell,
        args.defects_review,
        args.defects_acceptance,
        orchestrator_cell,
    ]
    body, row = fill_delivery_record(pr["body"] or "", values, args.overwrite)
    if row is None:
        if not args.repair:
            raise OrchError(
                "The PR body has no valid Delivery record table (## Delivery record with the record header); "
                "pass --repair to rewrite that section with these values"
            )
        body, row = rewrite_delivery_section(pr["body"] or "", values)
    changed = body != (pr["body"] or "")
    if changed and not args.dry_run:
        with_body_file(body, lambda path: gh(["pr", "edit", str(args.pr), "--repo", repo.selector, "--body-file", path], repo.cwd))
    result = {"pr": args.pr, "updated": changed and not args.dry_run, "changed": changed, "row": dict(zip(DELIVERY_HEADER, row))}
    unwritten = [name for name, value in zip(DELIVERY_HEADER[len(row):], values[len(row):]) if value is not None]
    if unwritten:
        result["notWritten"] = {
            "columns": unwritten,
            "reason": "the PR's table predates these columns; add them to its header, rule and row, then run again",
        }
    return result


# --- review and comments ---------------------------------------------------------------------


def review_marker(pr_number, sha):
    return f"<!-- orchestrate-review pr={pr_number} head={sha.lower()} -->"


def render_review(pr_number, sha, verdict, items, round_number=None, reason=None, main_merged=None,
                  own_checks=None, deviations=None, changes=(), open_items=()):
    if verdict == "accepted":
        title = "accepted"
    elif verdict == "changes-requested":
        title = f"changes requested (rework round {round_number or 1})"
    else:
        if not reason:
            raise OrchError("--reason is required for on-hold")
        title = f"on hold for {reason}"
    lines = [f"## Orchestrator review: {title}", ""]
    lines.append(f"On `{sha[:12]}`. {(main_merged or 'The branch is up to date with main').rstrip('.')}.")
    lines += ["", "| # | Acceptance item | Result |", "|---|---|---|"]
    for index, item in enumerate(items, 1):
        result = escape_cell(item["result"])
        evidence = escape_cell(item.get("evidence", ""))
        lines.append(f"| {index} | {escape_cell(item['item'])} | {result}{': ' + evidence if evidence else ''} |")
    for label, text in (("Own checks", own_checks), ("Deviations", deviations)):
        if text:
            lines += ["", f"{label}: {text.strip()}"]
    if changes:
        lines += ["", "Changes requested:", ""] + [f"{i}. {c.strip()}" for i, c in enumerate(changes, 1)]
    if open_items:
        lines += ["", "Open for the user:", ""] + [f"- {o.strip()}" for o in open_items]
    lines += ["", review_marker(pr_number, sha), ""]
    return "\n".join(lines)


def review_items(args):
    if args.items_file:
        with open(args.items_file, encoding="utf-8") as handle:
            items = json.load(handle)
    elif args.items:
        items = json.loads(args.items)
    else:
        names, results, evidence = args.item or [], args.result or [], args.evidence or []
        if not (len(names) == len(results) and len(evidence) in (0, len(names))):
            raise OrchError("Pass --item and --result (and --evidence) the same number of times")
        items = [
            {"item": n, "result": r, "evidence": evidence[i] if evidence else ""}
            for i, (n, r) in enumerate(zip(names, results))
        ]
    if not items or not all(isinstance(i, dict) and i.get("item") and i.get("result") for i in items):
        raise OrchError("Each acceptance item needs an item and a result")
    return items


def comment_count(repo, number, text):
    return sum(text in (c.get("body") or "") for c in repo.api(f"issues/{number}/comments", paginate=True))


def comment_exists(repo, number, marker):
    return comment_count(repo, number, marker) > 0


def cmd_review(args, repo):
    pr = repo.pr(args.pr, "headRefOid,state")
    sha = full_sha(args.sha, pr["headRefOid"])
    body = render_review(
        args.pr, sha, args.verdict, review_items(args), args.round, args.reason, args.main_merged,
        args.own_checks, args.deviations, args.change or [], args.open or [],
    )
    if args.print_only:
        return {"pr": args.pr, "posted": False, "body": body}
    marker = review_marker(args.pr, sha)
    if comment_exists(repo, args.pr, marker):
        return {"pr": args.pr, "posted": False, "reason": "A review for this head was already posted", "marker": marker}
    if not args.dry_run:
        with_body_file(body, lambda path: gh(["pr", "comment", str(args.pr), "--repo", repo.selector, "--body-file", path],
                                             repo.cwd, settled=lambda: comment_exists(repo, args.pr, marker)))
    return {"pr": args.pr, "posted": not args.dry_run, "marker": marker, "body": body if args.dry_run else None}


def cmd_post(args, repo):
    number = args.pr or args.issue
    with open(args.body_file, encoding="utf-8") as handle:
        body = handle.read()
    marker = f"<!-- orchestrate:{args.marker} -->" if args.marker else None
    if marker:
        if comment_exists(repo, number, marker):
            return {"number": number, "posted": False, "reason": "A comment with this marker already exists"}
        body = body.rstrip() + "\n\n" + marker + "\n"
    if not args.dry_run:
        kind = "pr" if args.pr else "issue"
        # Without a marker the same text may have been posted before, so count instead.
        needle = marker or body.strip()
        before = 0 if marker else comment_count(repo, number, needle)
        with_body_file(body, lambda path: gh([kind, "comment", str(number), "--repo", repo.selector, "--body-file", path],
                                             repo.cwd, settled=lambda: comment_count(repo, number, needle) > before))
    return {"number": number, "posted": not args.dry_run, "marker": marker}


# --- merge and cleanup -----------------------------------------------------------------------


def choose_merge_method(requested, repo_data):
    allowed = {
        "squash": repo_data.get("allow_squash_merge"),
        "merge": repo_data.get("allow_merge_commit"),
        "rebase": repo_data.get("allow_rebase_merge"),
    }
    known = any(isinstance(v, bool) for v in allowed.values())
    if requested:
        if known and allowed[requested] is False:
            raise OrchError(f"This repository does not allow {requested} merges")
        return requested
    if not known:
        raise OrchError("Could not read the allowed merge methods; pass --method (the one the project's instructions name)")
    if allowed["squash"]:
        return "squash"
    if allowed["merge"]:
        return "merge"
    raise OrchError("The repository allows neither squash merges nor merge commits; pass --method")


def update_local_default(repo, cwd):
    default = repo.default_branch
    git(["fetch", "origin"], cwd, LONG_TIMEOUT)
    holder = next((w for w in list_worktrees(cwd) if w["branch"] == default), None)
    try:
        if holder:
            git(["merge", "--ff-only", f"origin/{default}"], holder["path"], LONG_TIMEOUT)
        else:
            git(["fetch", ".", f"refs/remotes/origin/{default}:refs/heads/{default}"], cwd)
        return "updated"
    except OrchError as error:
        return f"not updated: {error}"


def cmd_merge(args, repo):
    pr = repo.pr(args.pr, "number,state,headRefOid,headRefName,baseRefName,isCrossRepository")
    sha = full_sha(args.sha, pr["headRefOid"])
    if pr["state"] == "CLOSED":
        raise OrchError(f"PR #{args.pr} is closed")
    result = {"pr": args.pr, "sha": sha, "retargeted": [], "remoteBranchDeleted": False}
    delete_branch = not args.keep_branch and not pr["isCrossRepository"] and pr["headRefName"] not in PROTECTED_BRANCHES

    def with_cleanup():
        if args.no_cleanup:
            result["cleanup"] = {"skipped": "--no-cleanup"}
        else:
            result["cleanup"] = merge_cleanup(repo, pr, sha, args.dry_run)
        return result

    if pr["state"] == "OPEN":
        method = choose_merge_method(args.method, repo.api("") or {})
        result["method"] = method
        if args.dry_run:
            result.update({"merged": False, "dryRun": True})
            return with_cleanup()
        def already_merged():
            if repo.pr(args.pr, "state")["state"] == "MERGED":
                return True
            require_gates()
            return False

        def require_gates():
            gates = check_gates(repo, args.pr, sha)
            if not gates["gatesPassed"]:
                raise OrchError(f'Merge blocked: {gates["outcome"]} (CI: {gates["ci"]}, Codex: {gates["codex"]})')

        require_gates()
        merge = gh(["pr", "merge", str(args.pr), "--repo", repo.selector, f"--{method}",
                    "--match-head-commit", sha], repo.cwd, LONG_TIMEOUT, check=False,
                   settled=already_merged)
        confirmed = None
        for _ in range(5):
            confirmed = repo.pr(args.pr, "state,headRefOid,mergeCommit")
            if confirmed["state"] == "MERGED":
                break
            time.sleep(2)
        if confirmed["state"] != "MERGED" or confirmed["headRefOid"].lower() != sha:
            raise OrchError(f"Merge not confirmed for PR #{args.pr} at {sha}: {(merge.stderr or merge.stdout).strip()[-800:]}")
        result["mergeCommit"] = (confirmed.get("mergeCommit") or {}).get("oid")
    else:
        result["alreadyMerged"] = True
        if args.dry_run:
            result.update({"merged": True, "dryRun": True})
            return with_cleanup()
    result["merged"] = True
    if delete_branch:
        # Deleting the head branch closes PRs stacked on it, so move them to this PR's base first.
        # Every page: gh pr list stops at 30 by default.
        dependents = repo.api(f"pulls?state=open&base={quote(pr['headRefName'], safe='')}", paginate=True)
        for dependent in dependents:
            gh(["pr", "edit", str(dependent["number"]), "--repo", repo.selector, "--base", pr["baseRefName"]], repo.cwd)
            result["retargeted"].append(dependent["number"])
        ref = f"repos/{repo.name}/git/ref/heads/{pr['headRefName']}"
        deleted = gh(["api", "--hostname", repo.host, "-X", "DELETE",
                      f"repos/{repo.name}/git/refs/heads/{pr['headRefName']}"], repo.cwd, check=False,
                     settled=lambda: "HTTP 404" in gh(["api", "--hostname", repo.host, ref], repo.cwd, check=False).stderr)
        result["remoteBranchDeleted"] = deleted.returncode == 0
    if not args.no_pull:
        result["localDefaultBranch"] = update_local_default(repo, repo.cwd)
    return with_cleanup()


def merge_cleanup(repo, pr, sha, dry_run):
    """`cleanup --branch <head>` for a merged PR, then the project's own cleanup command. Every
    failure is reported, never raised: the merge has happened whatever goes wrong here."""
    branch = pr["headRefName"]
    report = {}
    try:
        if pr["isCrossRepository"]:
            report["worktree"] = {"ok": True, "skipped": f"the head branch is in a fork; a local {branch} is another branch"}
        elif branch in PROTECTED_BRANCHES:
            report["worktree"] = {"ok": True, "skipped": f"{branch} is protected"}
        else:
            # The confirmed merged head is the only commit a local branch may be contained in.
            done = clean_up_worker(repo_root(repo.cwd), branch, None, lambda: [sha], dry_run=dry_run)
            report["worktree"] = dict({"ok": True}, **done)
    except CleanupRefused as refusal:
        report["worktree"] = {"ok": True, "skipped": str(refusal)}
    except Exception as error:  # noqa: BLE001 - a completed merge stays a success
        report["worktree"] = {"ok": False, "error": str(error)}
    try:
        report["project"] = project_cleanup(repo, pr, sha, dry_run)
    except Exception as error:  # noqa: BLE001
        report["project"] = {"ok": False, "error": str(error)}
    return report


def parse_project_cleanup(text):
    """The postMergeCleanup argument list in PROJECT_CONFIG's text, or None when it declares none."""
    config = json.loads(text)
    if not isinstance(config, dict):
        raise OrchError(f"{PROJECT_CONFIG} must hold a JSON object")
    command = config.get("postMergeCleanup")
    if command is None:
        return None
    if not isinstance(command, list) or not command or not all(isinstance(part, str) and part for part in command):
        raise OrchError(f'{PROJECT_CONFIG}: postMergeCleanup must be a list of arguments, such as ["./scripts/cleanup.sh"]')
    return command


def project_cleanup(repo, pr, sha, dry_run):
    """Run the project's post-merge cleanup command, without a shell, in the main checkout, and
    only while that checkout is on the default branch: on a PR branch the command is unreviewed."""
    checkout = next(w for w in list_worktrees(repo_root(repo.cwd)) if w["is_main"])
    main = checkout["path"]
    path = os.path.join(main, PROJECT_CONFIG)
    if not os.path.isfile(path):
        return None
    if checkout["branch"] != repo.default_branch:
        on = checkout["branch"] or "a detached HEAD"
        return {"ok": True, "skipped": f"the main checkout is on {on}, not {repo.default_branch}; {PROJECT_CONFIG} not read"}
    with open(path, encoding="utf-8") as handle:
        command = parse_project_cleanup(handle.read())
    if command is None:
        return None
    result = {"command": command, "cwd": main}
    if dry_run:
        return dict(result, dryRun=True)
    env = dict(os.environ, ORCH_PR=str(pr["number"]), ORCH_BRANCH=pr["headRefName"], ORCH_SHA=sha)
    done = run(command, cwd=main, timeout=LONG_TIMEOUT, check=False, env=env)
    output = "\n".join(part.strip() for part in (done.stdout, done.stderr) if part.strip())
    return dict(result, ok=done.returncode == 0, exitCode=done.returncode, output=output[-1500:])


def merged_pr_heads(repo, branch):
    prs = gh_json(["pr", "list", "--repo", repo.selector, "--head", branch, "--state", "merged",
                   "--json", "headRefOid", "--limit", "20"], repo.cwd) or []
    return [p["headRefOid"].lower() for p in prs]


def assess_branch(cwd, branch, heads_fn):
    if branch in PROTECTED_BRANCHES:
        return {"safe": False, "reason": f"{branch} is protected"}
    tip = git(["rev-parse", "--verify", "--quiet", f"refs/heads/{branch}^{{commit}}"], cwd, check=False)
    if tip.returncode != 0:
        return {"safe": True, "missing": True, "reason": f"No local branch {branch}"}
    tip = tip.stdout.strip()
    remotes = git(["for-each-ref", "--contains", tip, "--format=%(refname)", "refs/remotes"], cwd, check=False)
    if remotes.returncode == 0 and remotes.stdout.strip():
        return {"safe": True, "reason": f"{branch} is contained in {remotes.stdout.split()[0]}"}
    try:
        heads = heads_fn()
    except OrchError as error:
        return {"safe": False, "reason": f"{branch} is on no remote, and merged PRs could not be checked: {error}"}
    for head in heads:
        if head == tip or git(["merge-base", "--is-ancestor", tip, head], cwd, check=False).returncode == 0:
            return {"safe": True, "reason": f"{branch} is contained in the head of a merged PR"}
    count = git(["rev-list", "--count", tip, "--not", "--remotes"], cwd, check=False).stdout.strip() or "some"
    return {"safe": False, "reason": f"{branch} has {count} commit(s) that are on no remote and in no merged PR"}


def parse_start_time(text):
    try:
        return time.strptime(" ".join(text.split()), LOCK_START_FORMAT)
    except ValueError:
        return None


def process_start(pid):
    """When a running process started, in seconds since the epoch, or None if ps cannot say."""
    try:
        listed = run(["ps", "-o", "lstart=", "-p", str(pid)], check=False, env=dict(os.environ, LC_ALL="C", TZ="UTC"))
    except OrchError:
        return None
    started = parse_start_time(listed.stdout) if listed.returncode == 0 else None
    return calendar.timegm(started) if started else None


def lock_owner(reason):
    """Whether the process a worktree lock names still holds it. Only a lock shown to be stale
    (its pid gone, or reused by a process that started later) counts as released; one that names
    no process, or whose process cannot be compared, counts as held."""
    found = LOCK_OWNER.search(reason)
    if not found:
        return {"reason": reason, "live": True, "why": "the lock names no process"}
    pid = int(found.group(1))
    info = {"reason": reason, "pid": pid}
    if pid <= 0:
        return dict(info, live=True, why="the lock names no valid process")
    if os.name != "posix":  # os.kill(pid, 0) would terminate it on Windows
        return dict(info, live=True, why="processes cannot be checked on this system")
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return dict(info, live=False, why=f"pid {pid} is not running")
    except OSError:  # running, as another user
        return dict(info, live=True, why=f"pid {pid} is running")
    locked = parse_start_time(found.group(2))
    started = process_start(pid)
    if locked is None or started is None:
        return dict(info, live=True, why=f"pid {pid} is running; its start time could not be compared")
    # Claude Code writes the start in UTC; a lock in local time is read either way.
    candidates = [calendar.timegm(locked)]
    try:
        candidates.append(time.mktime(locked))
    except (OverflowError, ValueError):
        pass
    if any(abs(started - when) <= LOCK_START_TOLERANCE for when in candidates):
        return dict(info, live=True, why=f"pid {pid} is running")
    return dict(info, live=False, why=f"pid {pid} is now another process")


def disk_usage(path):
    """Bytes a directory takes on disk, a hard-linked file once, without following links."""
    total, seen, pending = 0, set(), [path]
    while pending:
        current = pending.pop()
        try:
            info = os.lstat(current)
        except OSError:
            continue
        is_dir = stat.S_ISDIR(info.st_mode)
        if info.st_nlink > 1 and not is_dir:
            if (info.st_dev, info.st_ino) in seen:
                continue
            seen.add((info.st_dev, info.st_ino))
        total += info.st_blocks * 512 if hasattr(info, "st_blocks") else info.st_size
        if is_dir:
            try:
                pending.extend(os.path.join(current, name) for name in os.listdir(current))
            except OSError:
                pass
    return total


def prune_build_output(path, dry_run=False):
    """Delete the BUILD_OUTPUT_DIRS in a worktree that git ignores and tracks nothing in, never
    through a symbolic link. Returns each path with its size and the total."""
    root = os.path.realpath(path)
    listed = git(["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"], root, LONG_TIMEOUT)
    paths, kept, total = [], [], 0
    for entry in listed.stdout.split("\0"):
        relative = entry.rstrip("/")
        if not entry.endswith("/") or os.path.basename(relative) not in BUILD_OUTPUT_DIRS:
            continue
        full = os.path.normpath(os.path.join(root, relative))
        if not os.path.lexists(full):  # went with a directory above it
            continue
        if os.path.islink(full) or os.path.realpath(full) != full or not os.path.isdir(full):
            kept.append({"path": full, "why": "a symbolic link, or reached through one"})
            continue
        if git(["check-ignore", "-q", "--", entry], root, check=False).returncode != 0:
            kept.append({"path": full, "why": "not ignored by git"})
            continue
        if git(["ls-files", "-z", "--", entry], root).stdout:
            kept.append({"path": full, "why": "holds tracked files"})
            continue
        size = disk_usage(full)
        if not dry_run:
            try:
                shutil.rmtree(full)
            except OSError as error:
                size -= disk_usage(full)
                kept.append({"path": full, "why": f"partly deleted: {error}"})
        paths.append({"path": full, "bytes": size})
        total += size
    return {"paths": paths, "bytes": total, "kept": kept}


class CleanupRefused(OrchError):
    """Cleanup would lose work or touch what is not a worker's; nothing was changed."""

    def __init__(self, reason, hint=""):
        super().__init__(reason)
        self.hint = hint


def clean_up_worker(root, branch, entry, heads_fn, keep_branch=False, discard_unpushed=False, force=False, dry_run=False):
    """Remove a worker's worktree and local branch once its commits are pushed or merged. A
    worktree whose lock a running process holds stays, branch included, and loses only its build
    output; a stale lock is released and the worktree removed like any other."""
    if entry is None and branch:
        entry = next((w for w in list_worktrees(root) if w["branch"] == branch), None)
    if entry and entry["is_main"]:
        raise CleanupRefused("Refusing to remove the main checkout")
    here = os.path.realpath(os.getcwd())
    if entry and (here == entry["path"] or here.startswith(entry["path"] + os.sep)):
        raise CleanupRefused(f"Run this from outside {entry['path']}")
    verdict = None
    if branch and not keep_branch:
        verdict = assess_branch(root, branch, heads_fn)
        if not verdict["safe"] and not discard_unpushed:
            raise CleanupRefused(verdict["reason"], "Push it first, or pass --discard-unpushed to throw it away.")
    elif entry and not branch and entry["head"] and not discard_unpushed:
        on_remote = git(["for-each-ref", "--contains", entry["head"], "--format=%(refname)", "refs/remotes"], root, check=False)
        if not on_remote.stdout.strip():
            raise CleanupRefused(f"{entry['path']} has a detached HEAD {entry['head'][:12]} that is on no remote",
                                 "Push it first, or pass --discard-unpushed.")
    result = {"branch": branch, "worktreeRemoved": None, "branchDeleted": False, "verdict": verdict}
    if dry_run:
        result["dryRun"] = True
    lock = lock_owner(entry["locked"]) if entry and entry["locked"] else None
    if lock:
        result["lock"] = lock
    if lock and lock["live"]:
        # Never override a held lock: keep the worktree and the branch checked out in it, and free
        # the space its build output takes.
        result["worktreeKept"] = entry["path"]
        result["buildOutput"] = prune_build_output(entry["path"], dry_run)
        return result
    if dry_run:
        return result
    if entry:
        if lock:
            git(["worktree", "unlock", entry["path"]], root)
        try:
            git(["worktree", "remove"] + (["--force"] if force else []) + [entry["path"]], root, LONG_TIMEOUT)
        except OrchError as error:
            raise OrchError(f"{error} (its stale lock was released)") if lock else error
        result["worktreeRemoved"] = entry["path"]
    if verdict and not verdict.get("missing"):
        if branch in PROTECTED_BRANCHES:
            raise OrchError(f"Refusing to delete protected branch {branch}")
        git(["branch", "-D", "--", branch], root)
        result["branchDeleted"] = True
    git(["worktree", "prune"], root, check=False)
    return result


def cmd_cleanup(args, repo):
    root = repo_root(repo.cwd)
    entry = None
    branch = args.branch
    if args.worktree:
        target = os.path.realpath(args.worktree)
        entry = next((w for w in list_worktrees(root) if w["path"] == target), None)
        if entry is None:
            raise OrchError(f"{target} is not a worktree of this repository")
        branch = entry["branch"]
    try:
        return clean_up_worker(root, branch, entry, lambda: merged_pr_heads(repo, branch), args.keep_branch,
                               args.discard_unpushed, args.force, args.dry_run)
    except CleanupRefused as refusal:
        raise OrchError(" ".join(part for part in (f"{refusal}.", refusal.hint, "Nothing was removed.") if part))


# --- worktrees and branch sync ---------------------------------------------------------------


def slugify(title, limit=40):
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")
    if len(slug) > limit:
        slug = slug[:limit].rsplit("-", 1)[0] or slug[:limit]
    return slug or "issue"


def cmd_worktree(args, repo):
    root = repo_root(repo.cwd)
    if args.branch:
        branch = args.branch
    else:
        if not args.issue:
            raise OrchError("Pass --issue (with --title or --slug) or --branch")
        title = args.title
        if not args.slug and not title:
            title = gh_json(["issue", "view", str(args.issue), "--repo", repo.selector, "--json", "title"], repo.cwd)["title"]
        branch = f"{args.issue}-{args.slug or slugify(title)}"
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/-]*", branch) or git(["check-ref-format", "--branch", branch], root, check=False).returncode:
        raise OrchError(f'Invalid branch name "{branch}"')
    parent = os.path.realpath(args.parent) if args.parent else os.path.join(os.path.dirname(root), os.path.basename(root) + "-worktrees")
    path = os.path.join(parent, branch.replace("/", "-"))
    base = args.base or f"origin/{repo.default_branch}"
    if not args.no_fetch:
        git(["fetch", "origin"], root, LONG_TIMEOUT)
    if os.path.exists(path):
        path = os.path.realpath(path)
        entry = next((w for w in list_worktrees(root) if w["path"] == path), None)
        top = git(["rev-parse", "--show-toplevel"], path, check=False)
        if top.returncode or os.path.realpath(top.stdout.strip()) != path or entry is None:
            raise OrchError(f"{path} exists but is not a worktree of this repository")
        if entry["is_main"] or entry["locked"] or entry["prunable"]:
            raise OrchError(f"{path} is the main checkout or is locked or incomplete; inspect and remove it first")
        if entry["branch"] != branch:
            raise OrchError(f"{path} is on {entry['branch'] or 'a detached HEAD'}, not {branch}")
        return {"branch": branch, "path": path, "created": False, "base": base}
    os.makedirs(parent, exist_ok=True)
    exists = git(["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], root, check=False).returncode == 0
    base_commit = None
    if exists:
        add = git(["worktree", "add", path, branch], root, LONG_TIMEOUT, check=False)
    else:
        base_commit = git(["rev-parse", "--verify", f"{base}^{{commit}}"], root).stdout.strip()
        add = git(["worktree", "add", "-b", branch, path, base], root, LONG_TIMEOUT, check=False)
    if add.returncode:
        git(["worktree", "remove", "--force", "--force", path], root, check=False)
        shutil.rmtree(path, ignore_errors=True)
        git(["worktree", "prune"], root, check=False)
        if base_commit:
            tip = git(["rev-parse", "--verify", "--quiet", f"refs/heads/{branch}"], root, check=False).stdout.strip()
            if tip == base_commit:
                git(["branch", "-D", "--", branch], root, check=False)
        raise OrchError(f"git worktree add failed and was cleaned up: {(add.stderr or add.stdout).strip()[-800:]}")
    return {"branch": branch, "path": os.path.realpath(path), "created": True, "base": base}


def cmd_sync(args, repo):
    root = repo_root(repo.cwd)
    worktrees = list_worktrees(root)
    if args.worktree:
        entry = next((w for w in worktrees if w["path"] == os.path.realpath(args.worktree)), None)
    else:
        entry = next((w for w in worktrees if w["branch"] == args.branch), None)
    if not entry or not entry["branch"] or entry["branch"] in PROTECTED_BRANCHES:
        raise OrchError("Select a worktree of this repository on a non-protected branch")
    path, branch = entry["path"], entry["branch"]
    if git(["status", "--porcelain"], path).stdout.strip():
        raise OrchError(f"{path} has uncommitted changes")
    if git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], path, check=False).returncode == 0:
        raise OrchError(f"{path} has a merge in progress")
    git(["fetch", "origin"], path, LONG_TIMEOUT)
    base = f"origin/{repo.default_branch}"
    merge = git(["merge", "--no-edit", base], path, LONG_TIMEOUT, check=False)
    if merge.returncode:
        conflicts = [f for f in git(["diff", "--name-only", "--diff-filter=U", "-z"], path).stdout.split("\0") if f]
        if git(["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], path, check=False).returncode == 0:
            git(["merge", "--abort"], path)
        if conflicts:
            return {"branch": branch, "merged": False, "conflicts": conflicts}
        raise OrchError(f"git merge failed: {(merge.stderr or merge.stdout).strip()[-800:]}")
    sha = git(["rev-parse", "HEAD"], path).stdout.strip()
    if not args.no_push:
        git(["push", "origin", f"HEAD:refs/heads/{branch}"], path, LONG_TIMEOUT)
    return {"branch": branch, "merged": True, "sha": sha, "pushed": not args.no_push, "conflicts": []}


# --- PR gates --------------------------------------------------------------------------------


def review_states(comments):
    for entry in comments:
        if (entry.get("user") or {}).get("login") != CODEX_BOT:
            continue
        marker = re.search(r"<!--\s*codex-review-state:v1\s+(.*?)\s*-->", entry.get("body") or "", re.S)
        if not marker:
            continue
        try:
            payload = json.loads(marker.group(1))
        except ValueError:
            continue
        if isinstance(payload, dict):
            yield entry, payload


def parse_codex_review(comments, inline, reactions, sha, reaction_since):
    """Codex's verdict for one commit, from its state markers, inline comments and reactions."""
    findings = []
    for entry in inline:
        if (entry.get("user") or {}).get("login") != CODEX_BOT or entry.get("in_reply_to_id"):
            continue
        if (entry.get("original_commit_id") or entry.get("commit_id")) != sha:
            continue
        title = (entry.get("body") or "").strip().split("\n", 1)[0]
        severity = re.search(r"\bP[0-4](?=\b|[-_])", title, re.I)
        excerpt = re.sub(r"!\[[^\]]*\]\([^)]*\)|</?sub>|\*\*", "", title).strip()[:180]
        findings.append({
            "path": entry.get("path"),
            "line": entry.get("line") or entry.get("original_line"),
            "severity": severity.group(0).upper() if severity else "unrated",
            "excerpt": excerpt,
        })
    states = {}
    foreign = False
    for _, payload in review_states(comments):
        for key in ("code_review", "security_review"):
            review = (payload or {}).get(key) or {}
            if review.get("commit_sha") == sha:
                states[key] = review
            elif review.get("commit_sha"):
                foreign = True
    reviews = list(states.values())
    if any(r.get("status") in ("failed", "error", "cancelled", "canceled") for r in reviews):
        return {"status": "failed", "findings": findings}
    code, security = states.get("code_review"), states.get("security_review")
    if code and code.get("status") == "completed" and (not security or security.get("status") in ("completed", "skipped")):
        unresolved = any(r.get("has_unresolved_findings") or (r.get("has_any_findings") and r.get("has_unresolved_findings") is not False) for r in reviews)
        return {"status": "findings" if findings or unresolved else "passed", "findings": findings}
    if not states and findings:
        return {"status": "findings", "findings": findings}
    approved = not states and not foreign and any(
        (r.get("user") or {}).get("login") == CODEX_BOT and r.get("content") == "+1"
        and parse_time(r["created_at"]).timestamp() > reaction_since
        for r in reactions
    )
    return {"status": "passed" if approved else "pending", "findings": findings}


def ci_status(checks, elapsed, grace):
    if any(c.get("bucket") in ("fail", "cancel") for c in checks):
        return "failed"
    if not checks:
        return "none" if elapsed >= grace else "pending"
    buckets = {c.get("bucket") for c in checks}
    if not buckets <= {"pass", "skipping"}:
        return "pending"
    return "passed" if "pass" in buckets else "skipped"


def gate_outcome(ci, codex):
    if "failed" in (ci, codex):
        return {"settled": True, "gatesPassed": False, "outcome": "gate failed"}
    if "pending" in (ci, codex):
        return {"settled": False, "gatesPassed": False, "outcome": "pending"}
    ok = ("passed", "skipped")
    if ci == "passed" and codex in ok:
        return {"settled": True, "gatesPassed": True, "outcome": "gates passed"}
    reasons = []
    if ci != "passed":
        reasons.append("no CI checks reported" if ci == "none" else f"CI {ci}")
    if codex not in ok:
        reasons.append("Codex findings" if codex == "findings" else f"Codex {codex}")
    return {"settled": True, "gatesPassed": False, "outcome": f"settled without passing ({', '.join(reasons)})"}


def read_checks(repo, pr):
    result = gh(["pr", "checks", str(pr), "--repo", repo.selector, "--json", "bucket,name,link"], repo.cwd, check=False)
    if result.stdout.strip().startswith("["):
        return json.loads(result.stdout)
    if re.search(r"no checks reported", result.stderr, re.I):
        return []
    raise OrchError(f"Could not read CI checks: {result.stderr.strip()[-500:]}")


REVIEW_QUERY = """
query($owner:String!, $name:String!, $pr:Int!, $endCursor:String) {
  repository(owner:$owner, name:$name) {
    policy: object(expression:"HEAD:.orchestrate.json") { ... on Blob { text } }
    pullRequest(number:$pr) {
      reviewThreads(first:100, after:$endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved
          last: comments(last:1) { nodes { body viewerDidAuthor authorAssociation } }
          comments(first:1) {
            totalCount
            nodes {
              author { login __typename }
              body url path originalLine
              originalCommit { oid }
              pullRequestReview { id submittedAt }
            }
          }
        }
      }
    }
  }
}
"""


def review_threads(repo, number):
    owner, name = repo.name.split("/")
    pages = gh_json(["api", "graphql", "--hostname", repo.host, "--paginate", "--slurp",
                     "-f", f"query={REVIEW_QUERY}", "-f", f"owner={owner}", "-f", f"name={name}",
                     "-F", f"pr={number}"], repo.cwd)
    threads = []
    enabled = None
    for page in pages or []:
        if page.get("errors"):
            raise OrchError("Cannot read review threads")
        data = page["data"]["repository"]
        policy = data["policy"]
        if policy is not None and not isinstance(policy.get("text"), str):
            raise OrchError("Cannot read .orchestrate.json on the default branch")
        config = json.loads(policy["text"]) if policy is not None else {}
        if not isinstance(config, dict) or not isinstance(config.get("codexReview", True), bool):
            raise OrchError(".orchestrate.json: codexReview must be a boolean")
        current = config.get("codexReview", True)
        if enabled is not None and current != enabled:
            raise OrchError("Review policy changed during pagination")
        enabled = current
        connection = data["pullRequest"]["reviewThreads"]
        for thread in connection["nodes"]:
            comments = thread["comments"]
            root = comments["nodes"][0]
            author = root["author"] or {}
            if author.get("__typename") != "Bot":
                continue
            login = author.get("login")
            if login not in (CODEX_BOT, CODEX_BOT.removesuffix("[bot]")):
                continue
            thread["root"] = root
            thread["answered"] = comments["totalCount"] > 1
            threads.append(thread)
    if enabled is None or connection["pageInfo"]["hasNextPage"]:
        raise OrchError("Incomplete review thread history")
    return enabled, threads


def tracked_issue(repo, reply):
    prefix = re.escape(f"https://{repo.selector}/issues/")
    match = re.search(prefix + r"(\d+)\b", reply, re.I)
    if not match:
        return False
    issue = repo.api(f"issues/{match.group(1)}")
    return bool(issue and "pull_request" not in issue)


def thread_handled(repo, thread, level, second):
    if not thread["isResolved"] or not thread["answered"]:
        return False
    reply = thread["last"]["nodes"][0]
    if second and level == "P2":
        return tracked_issue(repo, reply["body"])
    if second or level not in ("P0", "P1", "P2"):
        trusted = reply["viewerDidAuthor"] or reply["authorAssociation"] in ("OWNER", "MEMBER", "COLLABORATOR")
        return trusted and bool(re.match(r"Human decision:\s*\S", reply["body"].strip(), re.I))
    return True


def review_events(threads, sha, comments, reactions, commit_time):
    reviews = {}
    reviewed_heads = set()
    for thread in threads:
        root = thread["root"]
        review = root["pullRequestReview"]
        if not review or not review["submittedAt"] or not root["originalCommit"]:
            raise OrchError("Incomplete Codex review history")
        head = root["originalCommit"]["oid"]
        reviews[review["id"]] = (parse_time(review["submittedAt"]).timestamp(), head)
        reviewed_heads.add(head)

    events = [(time, review_id, head) for review_id, (time, head) in reviews.items()]
    for entry, payload in review_states(comments):
        code = payload.get("code_review") or {}
        head = code.get("commit_sha")
        if not head or head in reviewed_heads or code.get("status") == "skipped":
            continue
        date = entry.get("updated_at") or entry.get("created_at")
        events.append((parse_time(date).timestamp() if date else float("inf"), None, head))
        reviewed_heads.add(head)
    previous = any(time <= commit_time for time, _, _ in events)
    for reaction in reactions:
        if (reaction.get("user") or {}).get("login") != CODEX_BOT:
            continue
        if reaction.get("content") not in ("eyes", "+1"):
            continue
        time = parse_time(reaction["created_at"]).timestamp()
        if time <= commit_time:
            if not previous:
                events.append((time, None, "previous"))
                previous = True
        elif sha not in reviewed_heads:
            events.append((time, None, sha))
            reviewed_heads.add(sha)
    return events


def review_history(repo, threads, requests, sha, events):
    timeline = [(time, None, None) for time in requests]
    timeline.extend(events)
    rounds = 0
    pending = False
    current = False
    review_rounds = {}
    for _, review_id, head in sorted(timeline, key=lambda event: event[0]):
        if head is None or not pending:
            rounds += 1
        pending = head is None
        current = head == sha
        if review_id:
            review_rounds[review_id] = rounds

    findings = []
    for thread in threads:
        root = thread["root"]
        title = root["body"].strip().split("\n", 1)[0]
        severity = re.search(r"\bP[0-4](?=\b|[-_])", title, re.I)
        level = severity.group().upper() if severity else "unrated"
        second = review_rounds[root["pullRequestReview"]["id"]] >= 2
        if thread_handled(repo, thread, level, second):
            continue
        findings.append({"thread": thread["id"], "url": root["url"], "path": root["path"],
                         "line": root["originalLine"], "severity": level,
                         "excerpt": title[:180], "resolved": thread["isResolved"], "answered": thread["answered"]})
    return current, pending, {"reviewRound": rounds, "findings": findings}


def codex_gate(repo, number, sha, request):
    enabled, threads = review_threads(repo, number)
    if not enabled and not threads:
        if request:
            raise OrchError("Codex review is disabled")
        return {"codex": "skipped", "reviewRound": 0, "findings": []}
    comments = repo.api(f"issues/{number}/comments", paginate=True)
    requests = sorted(
        parse_time(c["created_at"]).timestamp() for c in comments
        if re.match(r"^@codex\s+review\b", (c.get("body") or "").strip(), re.I)
    )
    commit = repo.api(f"commits/{sha}")
    since = parse_time(commit["commit"]["committer"]["date"]).timestamp()
    reactions = repo.api(f"issues/{number}/reactions", paginate=True)
    events = review_events(threads, sha, comments, reactions, since)
    current, pending, result = review_history(repo, threads, requests, sha, events)
    findings = result["findings"]
    if result["reviewRound"] > 2:
        return dict(result, codex="round limit exceeded")
    if findings:
        if request:
            raise OrchError("Reply to and resolve all Codex threads before requesting another review")
        if any(f["severity"] not in ("P0", "P1", "P2") for f in findings):
            return dict(result, codex="human decision required")
        if result["reviewRound"] == 2 and any(f["severity"] != "P2" for f in findings):
            return dict(result, codex="human decision required")
        return dict(result, codex="findings")
    if not enabled:
        if request:
            raise OrchError("Codex review is disabled")
        return dict(result, codex="skipped")
    if pending:
        return dict(result, codex="pending")
    rounds = result["reviewRound"]
    if not current:
        if rounds >= 2:
            return dict(result, codex="human decision required")
        if request:
            full_sha(sha, repo.pr(number, "headRefOid")["headRefOid"])
            run(["gh", "pr", "comment", str(number), "--repo", repo.selector, "--body", "@codex review"], repo.cwd)
            return dict(result, reviewRound=rounds + 1, codex="pending")
        if rounds:
            return dict(result, codex="second review required")
    if requests:
        since = max(since, requests[-1])
    review = parse_codex_review(comments, [], reactions, sha, since)
    status = review["status"]
    current_threads = any(thread["root"]["originalCommit"]["oid"] == sha for thread in threads)
    if current and current_threads and status != "failed":
        if status == "findings":
            status = "passed"
        if status == "pending" and not any(
            (c.get("user") or {}).get("login") == CODEX_BOT and "codex-review-state:v1" in c.get("body", "")
            for c in comments
        ):
            status = "passed"
    return dict(result, codex=status)


def check_gates(repo, number, sha, elapsed=0, grace=0, request=False):
    checks = read_checks(repo, number)
    result = codex_gate(repo, number, sha, request)
    result.update(pr=number, sha=sha, ci=ci_status(checks, elapsed, grace))
    result["failedChecks"] = [c for c in checks if c.get("bucket") in ("fail", "cancel")]
    result["ciFailing"] = [c["name"] for c in result["failedChecks"]]
    if repo.pr(number, "headRefOid")["headRefOid"].lower() != sha:
        return dict(result, settled=True, gatesPassed=False, outcome="head changed; check the new head")
    result.update(gate_outcome(result["ci"], result["codex"]))
    return result


def cmd_gates(args, repo):
    started = time.time()
    head = repo.pr(args.pr, "headRefOid")["headRefOid"].lower()
    sha = full_sha(args.sha, head) if args.sha else head
    deadline = started + max(0, args.wait)
    request = args.request_review
    while True:
        result = check_gates(repo, args.pr, sha, time.time() - started, args.no_checks_grace, request)
        request = False
        if result["settled"] or time.time() >= deadline:
            return result
        time.sleep(min(args.interval, max(1, deadline - time.time())))


# --- milestone status, leftovers, brief ------------------------------------------------------


def find_milestone(repo, wanted):
    for milestone in repo.api("milestones?state=all", paginate=True):
        if str(milestone.get("number")) == str(wanted) or milestone.get("title") == wanted:
            return milestone
    raise OrchError(f"No milestone {wanted}")


def cmd_milestone_status(args, repo):
    milestone = find_milestone(repo, args.milestone)
    issues = [i for i in repo.api(f"issues?milestone={milestone['number']}&state=all", paginate=True) if "pull_request" not in i]
    merged = gh_json(["pr", "list", "--repo", repo.selector, "--state", "merged", "--limit", "300",
                      "--json", "number,mergedAt,closingIssuesReferences"], repo.cwd) or []
    closing = {}
    for pr in merged:
        for ref in pr.get("closingIssuesReferences") or []:
            closing.setdefault(ref.get("number"), []).append(pr)
    done = [i for i in issues if i["state"] == "closed"]
    open_ = [i for i in issues if i["state"] == "open"]
    today = datetime.date.today().isoformat()
    lines = [f"## Status: {milestone['title']} ({today})", "", f"{len(done)} of {len(issues)} issues done.", "", "Done:", ""]
    for issue in sorted(done, key=lambda i: i["number"]):
        prs = ", ".join(f"PR #{p['number']} merged {p['mergedAt'][:10]}" for p in closing.get(issue["number"], [])) or "no linked PR"
        lines.append(f"- #{issue['number']} {issue['title']} ({prs}). Evidence: <fill in>")
    lines += ["", "Open:", ""]
    for issue in sorted(open_, key=lambda i: i["number"]):
        lines.append(f"- #{issue['number']} {issue['title']}. Next step and whose call: <fill in>")
    lines += ["", "Metrics: tokens per PR by model, rework rate, escaped defects, orchestrator share: <fill in>", ""]
    text = "\n".join(lines)
    with open(args.out, "w", encoding="utf-8") as handle:
        handle.write(text)
    return {"milestone": milestone["title"], "out": os.path.abspath(args.out), "done": len(done), "open": len(open_),
            "toFill": text.count("<fill in>")}


def process_cwds():
    """pid -> cwd for the processes this user can see."""
    if os.path.isdir("/proc/self"):
        result = {}
        for name in os.listdir("/proc"):
            if name.isdigit():
                try:
                    result[int(name)] = os.readlink(f"/proc/{name}/cwd")
                except OSError:
                    continue
        return result
    listing = run(["lsof", "-a", "-d", "cwd", "-u", str(os.getuid()), "-Fpn"], check=False)
    output = listing.stdout
    if not re.search(r"^p\d+$", output, re.M):
        raise OrchError(f"Could not list processes with lsof (exit {listing.returncode}): "
                        f"{listing.stderr.strip()[-300:] or 'no output'}; check by hand with ps")
    result, pid = {}, None
    for line in output.splitlines():
        if line.startswith("p"):
            pid = int(line[1:])
        elif line.startswith("n") and pid is not None:
            result[pid] = line[1:]
    return result


def cmd_leftovers(args, repo):
    root = repo_root(repo.cwd)
    paths = [os.path.realpath(p) for p in args.path] if args.path else [w["path"] for w in list_worktrees(root) if not w["is_main"]]
    ignore = {os.getpid(), os.getppid()}
    hits = []
    for pid, cwd in process_cwds().items():
        if pid in ignore:
            continue
        real = os.path.realpath(cwd)
        if any(real == p or real.startswith(p + os.sep) for p in paths):
            hits.append((pid, real))
    processes = []
    for pid, cwd in sorted(hits):
        listed = run(["ps", "-o", "ppid=,etime=,command=", "-p", str(pid)], check=False)
        ps = listed.stdout.strip()
        if not ps:
            if listed.stderr.strip():
                raise OrchError(f"ps failed: {listed.stderr.strip()[-300:]}")
            continue
        ppid, etime, command = (ps.split(None, 2) + ["", ""])[:3]
        processes.append({"pid": pid, "ppid": int(ppid) if ppid.isdigit() else None, "elapsed": etime, "command": command, "cwd": cwd})
    return {"paths": paths, "processes": processes}


def cmd_brief(args, repo):
    template = args.template or os.path.join(SKILL_DIR, "templates", "brief.md")
    with open(template, encoding="utf-8") as handle:
        text = handle.read()
    one_line = (repo.description or "").strip().rstrip(".")
    replacements = [("<N>-<slug>", args.branch), ("<owner/repo>", repo.name), ("#<N>", f"#{args.issue}"), ("<N>", str(args.issue))]
    if one_line:
        replacements.append(("<one line: what the project is>", one_line))
    for placeholder, value in replacements:
        text = text.replace(placeholder, value)
    with open(args.out, "w", encoding="utf-8") as handle:
        handle.write(text)
    unfilled = sorted(set(re.findall(r"<[^<>\n]{3,}>", text)))
    return {"out": os.path.abspath(args.out), "unfilled": unfilled}


# --- command line ----------------------------------------------------------------------------


def build_parser():
    parser = argparse.ArgumentParser(
        prog="orch.py",
        description="Mechanical steps of the orchestrate workflow. Each subcommand prints one JSON object.",
    )
    parser.add_argument("-C", dest="cwd", default=os.getcwd(), help="Run as if started in this directory (a checkout of the project).")
    parser.add_argument("--repo", help="OWNER/REPO or HOST/OWNER/REPO. Default: the checkout's GitHub repository.")
    sub = parser.add_subparsers(dest="command", required=True, metavar="COMMAND")

    p = sub.add_parser("delivery-record", help="Fill the PR body's Delivery record row (empty cells only, unless --overwrite).")
    p.add_argument("--pr", type=int, required=True)
    p.add_argument("--model", action="append", help="Resolved implementer model ID; repeat for several.")
    p.add_argument("--tokens", type=int, help="Total implementer tokens.")
    p.add_argument("--tool-calls", type=int)
    p.add_argument("--usage", nargs="+", metavar="TARGET", help="Session IDs or files for usage.py; fills model, tokens, tool calls and implementation time.")
    p.add_argument("--usage-cwd", help="Directory the Pi sessions were started in (usage.py --cwd).")
    p.add_argument("--rework", type=int, help="Rework rounds.")
    p.add_argument("--dispatched-at", help="ISO time of the first dispatch; dispatch-to-merge runs to the merge (or now).")
    p.add_argument("--dispatch-to-merge", help="The cell text, instead of --dispatched-at.")
    p.add_argument("--implementation-seconds", type=float)
    p.add_argument("--defects-review")
    p.add_argument("--defects-acceptance")
    p.add_argument("--orchestrator-usage", nargs="+", metavar="TARGET", help="The orchestrator's own session ID(s) or file(s) for usage.py; fills Orchestrator tokens with what it used from --dispatched-at to the merge (or now).")
    p.add_argument("--orchestrator-tokens", type=int, help="The Orchestrator tokens cell, instead of --orchestrator-usage.")
    p.add_argument("--overwrite", action="store_true", help="Replace cells that already have text.")
    p.add_argument("--repair", action="store_true", help="If the section is missing or its table is broken, rewrite the section with these values.")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(handler=cmd_delivery_record)

    p = sub.add_parser("review", help="Render and post the review comment, once per PR head.")
    p.add_argument("--pr", type=int, required=True)
    p.add_argument("--sha", required=True, help="The reviewed head commit (must be the PR's current head).")
    p.add_argument("--verdict", choices=VERDICTS, required=True)
    p.add_argument("--round", type=int, help="Rework round, for changes-requested.")
    p.add_argument("--reason", help="Why, for on-hold.")
    p.add_argument("--main-merged", help='Sentence about merging main, e.g. "main merged in as abc1234, README conflict kept both sides".')
    p.add_argument("--item", action="append", help="Acceptance item; repeat, in order.")
    p.add_argument("--result", action="append", help="pass, fail or pending, one per --item.")
    p.add_argument("--evidence", action="append", help="One line of evidence, one per --item.")
    p.add_argument("--items", help='JSON list of {"item", "result", "evidence"} instead of the flags.')
    p.add_argument("--items-file", help="File with that JSON list.")
    p.add_argument("--own-checks")
    p.add_argument("--deviations")
    p.add_argument("--change", action="append", help="A requested change with its failing command and output; repeat.")
    p.add_argument("--open", action="append", help="A decision or manual check left for the user; repeat.")
    p.add_argument("--print-only", action="store_true", help="Return the body without posting.")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(handler=cmd_review)

    p = sub.add_parser("post", help="Post a comment from a file, optionally once per marker.")
    target = p.add_mutually_exclusive_group(required=True)
    target.add_argument("--pr", type=int)
    target.add_argument("--issue", type=int)
    p.add_argument("--body-file", required=True)
    p.add_argument("--marker", help="A key such as status-v1.2; a comment with the same key is not posted twice.")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(handler=cmd_post)

    p = sub.add_parser("merge", help="Merge the accepted head with an allowed method, update the local default branch, then clean up the head branch locally.")
    p.add_argument("--pr", type=int, required=True)
    p.add_argument("--sha", required=True, help="The accepted head commit.")
    p.add_argument("--method", choices=("squash", "merge", "rebase"), help="The project's named method. Default: squash if allowed, else merge.")
    p.add_argument("--keep-branch", action="store_true", help="Keep the remote head branch.")
    p.add_argument("--no-pull", action="store_true", help="Do not update the local default branch.")
    p.add_argument("--no-cleanup", action="store_true",
                   help="Leave the head branch's worktree and local branch, and skip the project's postMergeCleanup command.")
    p.add_argument("--dry-run", action="store_true", help="Change nothing; report the merge method and the cleanup plan.")
    p.set_defaults(handler=cmd_merge)

    p = sub.add_parser("cleanup", help="Remove a worker's worktree and local branch once its work is pushed or merged; a worktree locked by a running process keeps all but its ignored build output.")
    which = p.add_mutually_exclusive_group(required=True)
    which.add_argument("--branch")
    which.add_argument("--worktree")
    p.add_argument("--force", action="store_true", help="Remove the worktree even with uncommitted changes (they are lost).")
    p.add_argument("--keep-branch", action="store_true")
    p.add_argument("--discard-unpushed", action="store_true", help="Delete the branch even if its commits are on no remote and in no merged PR.")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(handler=cmd_cleanup)

    p = sub.add_parser("worktree", help="Create (or reuse) the worker worktree <N>-<slug> from origin's default branch.")
    p.add_argument("--issue", type=int)
    p.add_argument("--title", help="Issue title for the slug. Default: read from GitHub.")
    p.add_argument("--slug")
    p.add_argument("--branch", help="Full branch name instead of --issue/--slug.")
    p.add_argument("--base", help="Default: origin/<default branch>.")
    p.add_argument("--parent", help="Folder for worktrees. Default: ../<repo>-worktrees.")
    p.add_argument("--no-fetch", action="store_true")
    p.set_defaults(handler=cmd_worktree)

    p = sub.add_parser("sync", help="Merge origin's default branch into a PR worktree (no rebase) and push; aborts on conflicts.")
    which = p.add_mutually_exclusive_group(required=True)
    which.add_argument("--branch")
    which.add_argument("--worktree")
    p.add_argument("--no-push", action="store_true")
    p.set_defaults(handler=cmd_sync)

    p = sub.add_parser("gates", help="CI and Codex review status for the PR head.")
    p.add_argument("--pr", type=int, required=True)
    p.add_argument("--sha", help="Expected head. Default: the current head.")
    p.add_argument("--request-review", action="store_true", help="Request the first review or a second review on a new head.")
    p.add_argument("--wait", type=int, default=0, help="Keep checking for up to this many seconds until the gates settle.")
    p.add_argument("--interval", type=int, default=15)
    p.add_argument("--no-checks-grace", type=int, default=90, help="Seconds zero CI checks count as not registered yet (from the start of this command).")
    p.set_defaults(handler=cmd_gates)

    p = sub.add_parser("milestone-status", help="Write a status comment draft for a milestone to a file.")
    p.add_argument("--milestone", required=True, help="Title or number.")
    p.add_argument("--out", required=True)
    p.set_defaults(handler=cmd_milestone_status)

    p = sub.add_parser("leftovers", help="List processes still running in worker worktrees.")
    p.add_argument("--path", action="append", help="Directory to check; repeat. Default: every linked worktree.")
    p.set_defaults(handler=cmd_leftovers)

    p = sub.add_parser("brief", help="Fill the brief template's fixed fields into a file; the rest stays for the agent.")
    p.add_argument("--issue", type=int, required=True)
    p.add_argument("--branch", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--template")
    p.set_defaults(handler=cmd_brief)
    return parser


def main(argv=None):
    args = build_parser().parse_args(argv)
    try:
        args.cwd = os.path.realpath(args.cwd)
        repo = LocalOnly(args.cwd) if args.handler is cmd_leftovers else Repo(args.repo, args.cwd)
        result = args.handler(args, repo)
    except (OrchError, OSError, ValueError) as error:
        print(json.dumps({"ok": False, "error": str(error)}, indent=2))
        print(f"orch {args.command}: {error}", file=sys.stderr)
        return 1
    print(json.dumps(dict({"ok": True}, **result), indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
