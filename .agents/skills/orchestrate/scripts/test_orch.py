"""Tests for orch.py and usage.py: python3 -m unittest discover -s skills/orchestrate/scripts

Uses real git repositories in a temporary folder and a stand-in for gh that answers from a
JSON state file, so nothing touches GitHub.
"""

import itertools
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import orch  # noqa: E402
import usage  # noqa: E402

ORCH = os.path.join(HERE, "orch.py")

GH_STANDIN = r'''#!/usr/bin/env python3
import json, os, re, sys
state_file = os.environ["GH_STANDIN_STATE"]
with open(state_file) as handle:
    state = json.load(handle)
args = sys.argv[1:]
with open(state_file + ".log", "a") as handle:
    handle.write(json.dumps(args) + "\n")

def save():
    with open(state_file, "w") as handle:
        json.dump(state, handle)

def out(value):
    sys.stdout.write(json.dumps(value))
    sys.exit(0)

def fail(message):
    sys.stderr.write(message)
    sys.exit(1)

def flag(name):
    return args[args.index(name) + 1] if name in args else None

def read(path):
    with open(path) as handle:
        return handle.read()

cmd = args[:2]
# "drop": {"pr view": 2} fails the next two `gh pr view` calls before GitHub sees them.
drops = state.get("drop", {})
key = " ".join(cmd)
if drops.get(key):
    drops[key] -= 1; save()
    fail('Post "https://api.github.com/graphql": net/http: TLS handshake timeout')
if cmd == ["repo", "view"]:
    out(state["repo"])
if cmd == ["pr", "view"]:
    out(state["prs"][args[2]])
if cmd == ["issue", "view"]:
    out(state["issues"][args[2]])
if cmd == ["pr", "edit"]:
    pr = state["prs"][args[2]]
    if flag("--body-file"):
        pr["body"] = read(flag("--body-file"))
    if flag("--base"):
        pr["baseRefName"] = flag("--base")
    save(); sys.exit(0)
if cmd in (["pr", "comment"], ["issue", "comment"]):
    state["comments"].setdefault(args[2], []).append({"body": flag("--body") or read(flag("--body-file")), "user": {"login": "me"}, "created_at": "2026-12-01T00:00:00Z"})
    if state.get("reset_after_comment"):
        # The comment lands, the answer is lost.
        state["reset_after_comment"] = False; save()
        fail('Post "https://api.github.com/graphql": read tcp 198.18.0.1:50692->198.18.0.26:443: read: connection reset by peer')
    save(); sys.exit(0)
if cmd == ["pr", "merge"]:
    pr = state["prs"][args[2]]
    if state.get("merge_fail_once"):
        state["merge_fail_once"] = False; save(); fail("GraphQL: Base branch was modified")
    if flag("--match-head-commit") != pr["headRefOid"]:
        fail("head mismatch")
    pr["state"] = "MERGED"; pr["mergeCommit"] = {"oid": "f" * 40}
    state["merged_with"] = [a for a in args if a in ("--squash", "--merge", "--rebase")][0]
    save(); sys.exit(0)
if cmd == ["pr", "list"]:
    prs = list(state["prs"].values())
    if flag("--base"):
        prs = [p for p in prs if p["baseRefName"] == flag("--base")]
    if flag("--head"):
        prs = [p for p in prs if p["headRefName"] == flag("--head")]
    if flag("--state"):
        prs = [p for p in prs if p["state"] == flag("--state").upper()]
    out(prs)
if cmd == ["pr", "checks"]:
    checks = state["checks"].get(args[2])
    if not checks:
        fail("no checks reported on the 'x' branch")
    out(checks)
if args[0] == "api" and "repos/owner/repo/issues/42" in args:
    out({"number": 42})
if cmd == ["api", "graphql"]:
    pages = state.get("pages", [[]])
    policy = {"text": json.dumps(state["policy"])} if "policy" in state else None
    out([{"data": {"repository": {"policy": policy, "pullRequest": {"reviewThreads": {
        "nodes": nodes, "pageInfo": {"hasNextPage": i < len(pages) - 1}
    }}}}} for i, nodes in enumerate(pages)])
if args[0] == "api":
    endpoint = [a for a in args if a.startswith("repos/")][0].split("?")[0]
    if "-X" in args and flag("-X") == "DELETE":
        state["deleted_refs"].append(endpoint.rsplit("/", 1)[1]); save()
        if state.get("reset_after_delete"):
            state["reset_after_delete"] = False; save()
            fail('Delete "https://api.github.com/x": read: connection reset by peer')
        sys.exit(0)
    if "/git/ref/heads/" in endpoint:
        if endpoint.rsplit("/", 1)[1] in state["deleted_refs"]:
            fail("gh: Not Found (HTTP 404)")
        out({"ref": endpoint})
    if endpoint == "repos/owner/repo":
        out(state["settings"])
    match = re.match(r"repos/owner/repo/(issues|pulls)/(\d+)/(comments|reactions)$", endpoint)
    if match:
        kind, number, what = match.groups()
        key = {"comments": "comments" if kind == "issues" else "inline", "reactions": "reactions"}[what]
        out([state[key].get(number, [])])
    if endpoint == "repos/owner/repo/pulls":
        query = [a for a in args if a.startswith("repos/")][0]
        base = re.search(r"base=([^&]+)", query).group(1)
        out([[p for p in state["prs"].values() if p["baseRefName"] == base and p["state"] == "OPEN"]])
    if endpoint == "repos/owner/repo/milestones":
        out([state["milestones"]])
    if endpoint == "repos/owner/repo/issues":
        number = int(re.search(r"milestone=(\d+)", [a for a in args if a.startswith("repos/")][0]).group(1))
        out([[i for i in state["issues"].values() if i.get("milestone") == number]])
    if endpoint.startswith("repos/owner/repo/commits/"):
        out({"commit": {"committer": {"date": "2026-11-30T00:00:00Z"}}})
fail("gh stand-in: unhandled " + " ".join(args))
'''


def sh(cwd, *args):
    return subprocess.run(list(args), cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class Sandbox:
    """A project checkout with a bare origin, and gh answered from a state file."""

    def __init__(self):
        self.root = os.path.realpath(tempfile.mkdtemp(prefix="orch-test-"))
        self.origin = os.path.join(self.root, "origin.git")
        self.repo = os.path.join(self.root, "repo")
        sh(self.root, "git", "init", "-q", "--bare", self.origin)
        sh(self.root, "git", "init", "-q", "-b", "main", self.repo)
        sh(self.repo, "git", "config", "user.name", "Test")
        sh(self.repo, "git", "config", "user.email", "test@example.com")
        self.write("a.txt", "a\n")
        self.commit("init")
        sh(self.repo, "git", "remote", "add", "origin", self.origin)
        sh(self.repo, "git", "push", "-q", "origin", "main")
        sh(self.repo, "git", "fetch", "-q", "origin")
        sh(self.repo, "git", "remote", "set-head", "origin", "main")
        bin_dir = os.path.join(self.root, "bin")
        os.mkdir(bin_dir)
        gh = os.path.join(bin_dir, "gh")
        with open(gh, "w") as handle:
            handle.write(GH_STANDIN.replace("#!/usr/bin/env python3", "#!" + sys.executable, 1))
        os.chmod(gh, 0o755)
        self.state_file = os.path.join(self.root, "gh-state.json")
        self.env = dict(os.environ, PATH=bin_dir + os.pathsep + os.environ["PATH"], GH_STANDIN_STATE=self.state_file,
                        ORCH_GH_RETRY_DELAYS="0,0")
        self.set_state({
            "repo": {"nameWithOwner": "owner/repo", "url": "https://github.com/owner/repo",
                     "defaultBranchRef": {"name": "main"}, "description": "A test project."},
            "settings": {"allow_squash_merge": True, "allow_merge_commit": True, "allow_rebase_merge": True},
            "prs": {}, "comments": {}, "inline": {}, "reactions": {}, "checks": {}, "issues": {},
            "milestones": [], "deleted_refs": [],
        })

    def write(self, name, text, cwd=None):
        with open(os.path.join(cwd or self.repo, name), "w") as handle:
            handle.write(text)

    def commit(self, message, cwd=None):
        sh(cwd or self.repo, "git", "add", "-A")
        sh(cwd or self.repo, "git", "commit", "-qm", message)
        return sh(cwd or self.repo, "git", "rev-parse", "HEAD")

    def state(self):
        with open(self.state_file) as handle:
            return json.load(handle)

    def set_state(self, value):
        with open(self.state_file, "w") as handle:
            json.dump(value, handle)

    def update(self, **changes):
        state = self.state()
        state.update(changes)
        self.set_state(state)

    def calls(self):
        path = self.state_file + ".log"
        if not os.path.exists(path):
            return []
        with open(path) as handle:
            return [json.loads(line) for line in handle if line.strip()]

    def orch(self, *args, cwd=None, env=None):
        result = subprocess.run([sys.executable, ORCH, "-C", cwd or self.repo] + list(args),
                                cwd=cwd or self.repo, env=env or self.env, capture_output=True, text=True, timeout=120)
        payload = json.loads(result.stdout) if result.stdout.strip() else {}
        payload["_exit"] = result.returncode
        return payload

    def pr(self, number, head, branch, base="main", body="", merged_at=None):
        state = self.state()
        state["checks"][str(number)] = [{"bucket": "pass", "name": "tests"}]
        state["policy"] = {"codexReview": False}
        state["prs"][str(number)] = {
            "number": number, "state": "MERGED" if merged_at else "OPEN", "headRefOid": head, "headRefName": branch,
            "baseRefName": base, "isCrossRepository": False, "body": body, "mergedAt": merged_at, "mergeCommit": None,
            "closingIssuesReferences": [],
        }
        self.set_state(state)

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


PR_BODY = (
    "## Summary\n\nCloses #7\n\n## Acceptance\n\n1. `make test` passes\n\n"
    "## Delivery record\n\n<!-- Filled in by the orchestrator at merge. -->\n\n"
    "| Implementer model | Implementer tokens | Rework rounds | Dispatch to merge | Defects found in review | Defects found in acceptance |\n"
    "|---|---|---|---|---|---|\n"
    "| | | | | 2 | |\n"
    "\n## Notes\n\nKeep this.\n"
)


PR_BODY_7 = PR_BODY.replace(
    "Defects found in acceptance |\n|---|---|---|---|---|---|\n| | | | | 2 | |\n",
    "Defects found in acceptance | Orchestrator tokens |\n|---|---|---|---|---|---|---|\n| | | | | 2 | | |\n",
)


CLAUDE_UUIDS = itertools.count()


def claude_record(kind, timestamp, message, sidechain=False, **extra):
    return dict({"type": kind, "uuid": f"u-{next(CLAUDE_UUIDS)}", "sessionId": "s-main", "isSidechain": sidechain,
                 "timestamp": timestamp, "message": message}, **extra)


def claude_turn(message_id, timestamp, model, usage_numbers, blocks, sidechain=False):
    """One API response as Claude Code writes it: one record per content block, each repeating
    the message id and usage."""
    usage_numbers = dict(zip(("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens"), usage_numbers))
    return [
        claude_record("assistant", timestamp, {"id": message_id, "role": "assistant", "model": model,
                                               "content": [block], "usage": usage_numbers}, sidechain)
        for block in blocks
    ]


class SandboxTest(unittest.TestCase):
    def setUp(self):
        self.box = Sandbox()

    def tearDown(self):
        self.box.close()


class DeliveryRecordTest(SandboxTest):
    def test_fills_empty_cells_and_keeps_every_line_break(self):
        self.box.pr(10, "a" * 40, "7-x", body=PR_BODY)
        result = self.box.orch(
            "delivery-record", "--pr", "10", "--model", "prov/fast", "--model", "a|b", "--tokens", "1820",
            "--tool-calls", "14", "--rework", "1", "--dispatch-to-merge", "2h 05m", "--defects-acceptance", "none",
        )
        self.assertEqual(result["_exit"], 0, result)
        body = self.box.state()["prs"]["10"]["body"]
        expected_row = "| prov/fast, a\\|b | 1820 (14 tool calls) | 1 | 2h 05m | 2 | none |\n"
        self.assertEqual(body, PR_BODY.replace("| | | | | 2 | |\n", expected_row))
        self.assertTrue(any(call[:2] == ["pr", "edit"] and "--body-file" in call for call in self.box.calls()))

        again = self.box.orch("delivery-record", "--pr", "10", "--rework", "3")
        self.assertFalse(again["changed"])
        overwritten = self.box.orch("delivery-record", "--pr", "10", "--rework", "3", "--overwrite")
        self.assertEqual(overwritten["row"]["Rework rounds"], "3")

    def test_crlf_bodies_keep_their_line_endings(self):
        crlf = PR_BODY.replace("\n", "\r\n")
        body, row = orch.fill_delivery_record(crlf, ["m", "1", 0, None, None, None])
        self.assertEqual(body, crlf.replace("| | | | | 2 | |\r\n", "| m | 1 | 0 |  | 2 |  |\r\n"))
        self.assertEqual(row[0], "m")

    def test_refuses_a_body_without_the_table(self):
        self.box.pr(11, "b" * 40, "8-y", body="## Summary\n")
        result = self.box.orch("delivery-record", "--pr", "11", "--rework", "0")
        self.assertEqual(result["_exit"], 1)
        self.assertIn("no valid Delivery record table", result["error"])
        repaired = self.box.orch("delivery-record", "--pr", "11", "--rework", "0", "--repair")
        self.assertEqual(repaired["_exit"], 0, repaired)
        body = self.box.state()["prs"]["11"]["body"]
        self.assertTrue(body.startswith("## Summary\n\n## Delivery record\n"))
        self.assertIn("|  |  | 0 |  |  |  |  |\n", body)

    def test_repair_rewrites_a_table_whose_line_breaks_were_lost(self):
        # The reported failure: the line break after a row's closing pipe is gone.
        mangled = PR_BODY.replace("|---|---|---|---|---|---|\n", "|---|---|---|---|---|---|")
        self.box.pr(13, "c" * 40, "9-m", body=mangled)
        refused = self.box.orch("delivery-record", "--pr", "13", "--rework", "1")
        self.assertEqual(refused["_exit"], 1)
        fixed = self.box.orch("delivery-record", "--pr", "13", "--rework", "1", "--model", "m", "--repair")
        self.assertEqual(fixed["_exit"], 0, fixed)
        body = self.box.state()["prs"]["13"]["body"]
        self.assertTrue(body.startswith(PR_BODY.split("## Delivery record")[0]))
        self.assertTrue(body.endswith("\n## Notes\n\nKeep this.\n"))
        _, row = orch.fill_delivery_record(body, [None] * 7)
        self.assertEqual(row[:3], ["m", "", "1"])

    def test_usage_fills_model_tokens_and_implementation_time(self):
        session = os.path.join(self.box.root, "session.jsonl")
        with open(session, "w") as handle:
            for record in (
                {"type": "session", "id": "s1", "cwd": self.box.repo, "timestamp": "2026-11-30T00:00:00Z"},
                {"type": "message", "timestamp": "2026-11-30T00:10:00Z", "message": {
                    "role": "assistant", "model": "prov/fast", "content": [{"type": "toolCall"}],
                    "usage": {"input": 900, "output": 100}}},
            ):
                handle.write(json.dumps(record) + "\n")
        self.box.pr(12, "c" * 40, "9-z", body=PR_BODY)
        result = self.box.orch("delivery-record", "--pr", "12", "--usage", session, "--dispatched-at", "2026-11-30T00:00:00Z")
        self.assertEqual(result["_exit"], 0, result)
        self.assertEqual(result["row"]["Implementer model"], "prov/fast")
        self.assertEqual(result["row"]["Implementer tokens"], "1000 (1 tool calls)")
        self.assertIn("(10m 00s implementation)", result["row"]["Dispatch to merge"])


    def test_seven_column_table_takes_the_orchestrator_cell_and_a_legacy_table_says_it_cannot(self):
        self.box.pr(14, "d" * 40, "10-o", body=PR_BODY_7)
        result = self.box.orch("delivery-record", "--pr", "14", "--rework", "0", "--orchestrator-tokens", "4200")
        self.assertEqual(result["_exit"], 0, result)
        self.assertEqual(result["row"]["Orchestrator tokens"], "4200")
        self.assertNotIn("notWritten", result)
        self.assertIn("|  |  | 0 |  | 2 |  | 4200 |\n", self.box.state()["prs"]["14"]["body"])

        self.box.pr(15, "e" * 40, "11-l", body=PR_BODY)
        legacy = self.box.orch("delivery-record", "--pr", "15", "--rework", "0", "--orchestrator-tokens", "4200")
        self.assertEqual(legacy["_exit"], 0, legacy)
        self.assertEqual(legacy["row"]["Rework rounds"], "0")
        self.assertEqual(legacy["notWritten"]["columns"], ["Orchestrator tokens"])
        self.assertIn("|  |  | 0 |  | 2 |  |\n", self.box.state()["prs"]["15"]["body"])

    def test_orchestrator_usage_counts_only_from_the_dispatch_to_the_merge(self):
        session = os.path.join(self.box.root, "orchestrator.jsonl")
        records = (
            claude_turn("m1", "2026-11-30T00:00:00Z", "claude-opus-x", (5, 1000, 100, 50), [{"type": "text"}])
            + claude_turn("m2", "2026-11-30T01:00:00Z", "claude-opus-x", (5, 2000, 100, 60), [{"type": "thinking"}, {"type": "tool_use", "id": "t1"}])
            + claude_turn("s1", "2026-11-30T01:10:00Z", "claude-sonnet-x", (1, 9999, 1, 1), [{"type": "tool_use", "id": "t9"}], sidechain=True)
            + claude_turn("m3", "2026-11-30T03:00:00Z", "claude-opus-x", (5, 3000, 100, 70), [{"type": "text"}])
        )
        with open(session, "w") as handle:
            handle.write("".join(json.dumps(r) + "\n" for r in records))
        self.box.pr(16, "f" * 40, "12-u", body=PR_BODY_7, merged_at="2026-11-30T02:00:00Z")
        result = self.box.orch("delivery-record", "--pr", "16", "--orchestrator-usage", session,
                               "--dispatched-at", "2026-11-30T00:30:00Z")
        self.assertEqual(result["_exit"], 0, result)
        self.assertEqual(result["row"]["Orchestrator tokens"], "2165 (1 turns)")

        refused = self.box.orch("delivery-record", "--pr", "16", "--orchestrator-usage", session)
        self.assertEqual(refused["_exit"], 1)
        self.assertIn("--dispatched-at", refused["error"])


class ReviewTest(SandboxTest):
    def test_renders_a_valid_table_and_posts_once_per_head(self):
        head = "d" * 40
        self.box.pr(20, head, "7-x")
        items = json.dumps([
            {"item": "`make test` passes", "result": "pass", "evidence": "42 tests, 0 failures"},
            {"item": "a | b\nsplit", "result": "fail", "evidence": "exit 1:\nline two"},
        ])
        result = self.box.orch("review", "--pr", "20", "--sha", head[:9], "--verdict", "changes-requested", "--round", "2",
                               "--items", items, "--change", "Fix the parser: `make test` exits 1", "--open", "Pick a license")
        self.assertEqual(result["_exit"], 0, result)
        body = self.box.state()["comments"]["20"][0]["body"]
        self.assertIn("## Orchestrator review: changes requested (rework round 2)", body)
        rows = [line for line in body.splitlines() if line.startswith("| ")]
        self.assertEqual(rows, [
            "| # | Acceptance item | Result |",
            "| 1 | `make test` passes | pass: 42 tests, 0 failures |",
            "| 2 | a \\| b split | fail: exit 1: line two |",
        ])
        self.assertIn(orch.review_marker(20, head), body)

        again = self.box.orch("review", "--pr", "20", "--sha", head, "--verdict", "accepted",
                              "--item", "x", "--result", "pass")
        self.assertFalse(again["posted"])
        self.assertEqual(len(self.box.state()["comments"]["20"]), 1)

        stale = self.box.orch("review", "--pr", "20", "--sha", "e" * 40, "--verdict", "accepted", "--item", "x", "--result", "pass")
        self.assertEqual(stale["_exit"], 1)

    def test_post_with_a_marker_posts_once(self):
        draft = os.path.join(self.box.root, "status.md")
        with open(draft, "w") as handle:
            handle.write("## Status\n\n- line one\n- line two\n")
        first = self.box.orch("post", "--issue", "3", "--body-file", draft, "--marker", "status-v1")
        second = self.box.orch("post", "--issue", "3", "--body-file", draft, "--marker", "status-v1")
        self.assertTrue(first["posted"])
        self.assertFalse(second["posted"])
        self.assertTrue(self.box.state()["comments"]["3"][0]["body"].startswith("## Status\n\n- line one\n- line two\n"))


class NetworkRetryTest(SandboxTest):
    def count(self, *cmd):
        return sum(1 for call in self.box.calls() if call[:len(cmd)] == list(cmd))

    def test_only_network_failures_count_as_transient(self):
        for text in ('Post "https://api.github.com/graphql": net/http: TLS handshake timeout',
                     'Get "https://api.github.com/repos/o/r": read tcp 1.2.3.4:5->6.7.8.9:443: read: connection reset by peer',
                     'Post "https://api.github.com/graphql": EOF',
                     "gh: Bad Gateway (HTTP 502)"):
            self.assertTrue(orch.TRANSIENT_GH_ERROR.search(text), text)
        for text in ("GraphQL: Base branch was modified", "gh: Not Found (HTTP 404)", "head mismatch",
                     "HTTP 422: Validation Failed", "no checks reported on the 'x' branch"):
            self.assertFalse(orch.TRANSIENT_GH_ERROR.search(text), text)

    def test_a_read_that_fails_twice_on_the_network_succeeds_on_the_third_attempt(self):
        head = "d" * 40
        self.box.pr(20, head, "7-x")
        self.box.update(drop={"pr view": 2})
        result = self.box.orch("review", "--pr", "20", "--sha", head, "--verdict", "accepted", "--print-only",
                               "--item", "tests", "--result", "pass", "--evidence", "ok")
        self.assertEqual(result["_exit"], 0, result)
        self.assertEqual(self.count("pr", "view"), 3)

    def test_a_network_failure_that_lasts_is_reported_with_the_attempt_count(self):
        head = "d" * 40
        self.box.pr(20, head, "7-x")
        self.box.update(drop={"pr view": 9})
        result = self.box.orch("review", "--pr", "20", "--sha", head, "--verdict", "accepted", "--print-only")
        self.assertEqual(result["_exit"], 1, result)
        self.assertIn("TLS handshake timeout", result["error"])
        self.assertIn("3 attempts", result["error"])
        self.assertEqual(self.count("pr", "view"), 3)  # two delays configured, so three attempts

    def test_a_refusal_from_github_is_not_retried(self):
        result = self.box.orch("review", "--pr", "99", "--sha", "d" * 40, "--verdict", "accepted", "--print-only")
        self.assertEqual(result["_exit"], 1, result)
        self.assertEqual(self.count("pr", "view"), 1)

    def test_a_comment_that_landed_before_the_connection_dropped_is_not_posted_twice(self):
        head = "d" * 40
        self.box.pr(20, head, "7-x")
        self.box.update(reset_after_comment=True)
        result = self.box.orch("review", "--pr", "20", "--sha", head, "--verdict", "accepted",
                               "--item", "tests", "--result", "pass", "--evidence", "ok")
        self.assertEqual(result["_exit"], 0, result)
        self.assertTrue(result["posted"])
        self.assertEqual(len(self.box.state()["comments"]["20"]), 1)
        self.assertEqual(self.count("pr", "comment"), 1)

        body = os.path.join(self.box.root, "status.md")
        with open(body, "w") as handle:
            handle.write("Status without a marker\n")
        self.box.update(reset_after_comment=True)
        posted = self.box.orch("post", "--issue", "20", "--body-file", body)
        self.assertEqual(posted["_exit"], 0, posted)
        self.assertEqual(len(self.box.state()["comments"]["20"]), 2)

        # The same text again: the earlier comment must not pass for this one.
        self.box.update(drop={"issue comment": 1})
        again = self.box.orch("post", "--issue", "20", "--body-file", body)
        self.assertEqual(again["_exit"], 0, again)
        self.assertEqual(len(self.box.state()["comments"]["20"]), 3)

    def test_a_comment_that_never_reached_github_is_posted_on_the_next_attempt(self):
        head = "d" * 40
        self.box.pr(20, head, "7-x")
        self.box.update(drop={"pr comment": 1})
        result = self.box.orch("review", "--pr", "20", "--sha", head, "--verdict", "accepted",
                               "--item", "tests", "--result", "pass", "--evidence", "ok")
        self.assertEqual(result["_exit"], 0, result)
        self.assertEqual(len(self.box.state()["comments"]["20"]), 1)
        self.assertEqual(self.count("pr", "comment"), 2)


    def test_a_dropped_merge_is_tried_again_and_a_branch_delete_that_landed_counts_as_done(self):
        head = "d" * 40
        self.box.pr(40, head, "40-feature")
        self.box.update(reset_after_delete=True, drop={"pr merge": 1})
        result = self.box.orch("merge", "--pr", "40", "--sha", head, "--no-pull")
        self.assertEqual(result["_exit"], 0, result)
        self.assertTrue(result["merged"])
        self.assertTrue(result["remoteBranchDeleted"])
        self.assertEqual(self.box.state()["deleted_refs"], ["40-feature"])
        self.assertEqual(self.count("pr", "merge"), 2)


class MergeAndCleanupTest(SandboxTest):
    def branch_with_commit(self, branch, pushed=True):
        worktree = os.path.join(self.box.root, "repo-worktrees", branch)
        sh(self.box.repo, "git", "worktree", "add", "-q", "-b", branch, worktree, "origin/main")
        self.box.write(f"{branch}.txt", branch + "\n", cwd=worktree)
        head = self.box.commit(branch, cwd=worktree)
        if pushed:
            sh(worktree, "git", "push", "-q", "origin", branch)
        return worktree, head

    def test_merge_picks_an_allowed_method_retargets_stacked_prs_and_confirms(self):
        worktree, head = self.branch_with_commit("30-feature")
        self.box.pr(30, head, "30-feature")
        self.box.pr(31, "9" * 40, "31-stacked", base="30-feature")
        for number in range(100, 135):  # more than gh pr list's default page of 30
            self.box.pr(number, "7" * 40, f"{number}-stacked", base="30-feature")
        self.box.update(settings={"allow_squash_merge": False, "allow_merge_commit": True, "allow_rebase_merge": False},
                        merge_fail_once=True)

        failed = self.box.orch("merge", "--pr", "30", "--sha", head)
        self.assertEqual(failed["_exit"], 1)
        self.assertIn("Merge not confirmed", failed["error"])
        self.assertEqual(self.box.state()["prs"]["31"]["baseRefName"], "30-feature")
        self.assertEqual(self.box.state()["deleted_refs"], [])
        merged = self.box.orch("merge", "--pr", "30", "--sha", head)
        self.assertEqual(merged["_exit"], 0, merged)
        state = self.box.state()
        self.assertEqual((merged["method"], state["merged_with"]), ("merge", "--merge"))
        self.assertEqual(state["prs"]["31"]["baseRefName"], "main")
        self.assertEqual(len(merged["retargeted"]), 36)
        self.assertTrue(all(state["prs"][str(n)]["baseRefName"] == "main" for n in range(100, 135)))
        self.assertEqual(state["deleted_refs"], ["30-feature"])
        self.assertEqual(merged["localDefaultBranch"], "updated")

        wrong = self.box.orch("merge", "--pr", "30", "--sha", "0" * 40)
        self.assertEqual(wrong["_exit"], 1)

    def test_an_already_merged_pr_still_moves_stacked_prs_before_its_branch_is_deleted(self):
        _, head = self.branch_with_commit("32-done")
        self.box.pr(32, head, "32-done")
        self.box.pr(33, "8" * 40, "33-next", base="32-done")
        state = self.box.state()
        state["prs"]["32"]["state"] = "MERGED"
        self.box.set_state(state)
        result = self.box.orch("merge", "--pr", "32", "--sha", head, "--no-pull")
        self.assertEqual(result["_exit"], 0, result)
        self.assertTrue(result["alreadyMerged"])
        self.assertEqual(result["retargeted"], [33])
        self.assertEqual(self.box.state()["prs"]["33"]["baseRefName"], "main")
        self.assertEqual(self.box.state()["deleted_refs"], ["32-done"])

    def test_cleanup_keeps_unpushed_work_unless_told_to_discard_it(self):
        worktree, _ = self.branch_with_commit("40-local", pushed=False)
        refused = self.box.orch("cleanup", "--branch", "40-local")
        self.assertEqual(refused["_exit"], 1)
        self.assertIn("Nothing was removed", refused["error"])
        self.assertTrue(os.path.isdir(worktree))
        discarded = self.box.orch("cleanup", "--branch", "40-local", "--discard-unpushed")
        self.assertTrue(discarded["branchDeleted"])
        self.assertFalse(os.path.exists(worktree))

    def test_cleanup_accepts_a_squash_merged_branch_whose_remote_branch_is_gone(self):
        worktree, head = self.branch_with_commit("41-merged", pushed=False)
        self.box.pr(41, head, "41-merged")
        state = self.box.state()
        state["prs"]["41"]["state"] = "MERGED"
        self.box.set_state(state)
        result = self.box.orch("cleanup", "--worktree", worktree)
        self.assertEqual(result["_exit"], 0, result)
        self.assertIn("merged PR", result["verdict"]["reason"])
        self.assertTrue(result["branchDeleted"])

    def test_cleanup_checks_a_detached_worktree_too(self):
        worktree = os.path.join(self.box.root, "repo-worktrees", "detached")
        sh(self.box.repo, "git", "worktree", "add", "-q", "--detach", worktree, "origin/main")
        self.box.write("d.txt", "d\n", cwd=worktree)
        self.box.commit("detached work", cwd=worktree)
        refused = self.box.orch("cleanup", "--worktree", worktree)
        self.assertEqual(refused["_exit"], 1)
        self.assertIn("detached HEAD", refused["error"])
        self.assertTrue(os.path.isdir(worktree))

    def test_cleanup_refuses_the_main_checkout(self):
        result = self.box.orch("cleanup", "--worktree", self.box.repo)
        self.assertEqual(result["_exit"], 1)


def utc_start(pid):
    """A process's start time as Claude Code writes it into a worktree lock."""
    return sh(HERE, "env", "LC_ALL=C", "TZ=UTC", "ps", "-o", "lstart=", "-p", str(pid))


def claude_lock(pid, start):
    return f"claude agent agent-a1b2c3 (pid {pid} start {start})"


class MergeTimeCleanupTest(SandboxTest):
    def worker(self, branch, pushed=True, unignored=False):
        """A pushed worker branch in its own worktree, with build output git ignores and, if asked,
        untracked files it does not ignore (which keep git from removing the worktree)."""
        worktree = os.path.join(self.box.root, "repo-worktrees", branch)
        sh(self.box.repo, "git", "worktree", "add", "-q", "-b", branch, worktree, "origin/main")
        self.box.write(".gitignore", "target/\nbuild/\n.build/\n!keep/build/\n", cwd=worktree)
        self.box.write(f"{branch}.txt", branch + "\n", cwd=worktree)
        os.makedirs(os.path.join(worktree, ".build"))
        self.box.write(".build/tracked.txt", "tracked\n", cwd=worktree)
        sh(worktree, "git", "add", "-A")
        sh(worktree, "git", "add", "-f", ".build/tracked.txt")
        sh(worktree, "git", "commit", "-qm", branch)
        head = sh(worktree, "git", "rev-parse", "HEAD")
        if pushed:
            sh(worktree, "git", "push", "-q", "origin", branch)
        for name, size in (("target/debug/app", 200_000), ("build/obj/x.o", 50_000), (".build/cache.bin", 10_000)):
            os.makedirs(os.path.dirname(os.path.join(worktree, name)), exist_ok=True)
            self.box.write(name, "x" * size, cwd=worktree)
        if not unignored:
            return worktree, head
        os.makedirs(os.path.join(worktree, "keep", "build"))
        self.box.write("keep/build/notes.txt", "not ignored\n", cwd=worktree)
        outside = os.path.join(self.box.root, "outside")
        os.makedirs(outside, exist_ok=True)
        self.box.write("keep.txt", "outside\n", cwd=outside)
        os.makedirs(os.path.join(worktree, "linked"))
        os.symlink(outside, os.path.join(worktree, "linked", "target"))
        return worktree, head

    def declare(self, *command):
        self.box.write(".orchestrate.json", json.dumps({"postMergeCleanup": list(command)}))

    def hook_writes(self, marker):
        code = ("import json, os, sys; json.dump(dict({k: os.environ[k] for k in ('ORCH_PR', 'ORCH_BRANCH', 'ORCH_SHA')},"
                " cwd=os.getcwd()), open(sys.argv[1], 'w'))")
        self.declare(sys.executable, "-c", code, marker)

    def has_branch(self, branch):
        return subprocess.run(["git", "show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], cwd=self.box.repo).returncode == 0

    def test_merge_removes_the_head_worktree_and_branch_then_runs_the_project_command(self):
        worktree, head = self.worker("50-done")
        self.box.pr(50, head, "50-done")
        marker = os.path.join(self.box.root, "hook.json")
        self.hook_writes(marker)
        merged = self.box.orch("merge", "--pr", "50", "--sha", head)
        self.assertEqual(merged["_exit"], 0, merged)
        local = merged["cleanup"]["worktree"]
        self.assertEqual((local["ok"], local["worktreeRemoved"], local["branchDeleted"]), (True, worktree, True))
        self.assertFalse(os.path.exists(worktree))
        self.assertFalse(self.has_branch("50-done"))
        project = merged["cleanup"]["project"]
        self.assertEqual((project["ok"], project["exitCode"], project["cwd"]), (True, 0, self.box.repo))
        with open(marker) as handle:
            self.assertEqual(json.load(handle), {"ORCH_PR": "50", "ORCH_BRANCH": "50-done", "ORCH_SHA": head,
                                                 "cwd": self.box.repo})

    def test_a_failed_cleanup_leaves_the_merge_reported_as_merged(self):
        worktree, head = self.worker("51-dirty")
        self.box.write("51-dirty.txt", "uncommitted\n", cwd=worktree)
        self.box.pr(51, head, "51-dirty")
        self.declare(sys.executable, "-c", "import sys; print('cleanup broke'); sys.exit(3)")
        merged = self.box.orch("merge", "--pr", "51", "--sha", head)
        self.assertEqual(merged["_exit"], 0, merged)
        self.assertTrue(merged["ok"] and merged["merged"] and merged["remoteBranchDeleted"])
        self.assertFalse(merged["cleanup"]["worktree"]["ok"])
        self.assertIn("modified or untracked", merged["cleanup"]["worktree"]["error"])
        self.assertTrue(os.path.isfile(os.path.join(worktree, "51-dirty.txt")))
        project = merged["cleanup"]["project"]
        self.assertEqual((project["ok"], project["exitCode"], project["output"]), (False, 3, "cleanup broke"))

        self.box.write(".orchestrate.json", '{"postMergeCleanup": "./not-a-list.sh"}')
        again = self.box.orch("merge", "--pr", "51", "--sha", head)
        self.assertEqual(again["_exit"], 0, again)
        self.assertTrue(again["alreadyMerged"])
        self.assertIn("must be a list of arguments", again["cleanup"]["project"]["error"])

    def test_a_live_locked_worktree_stays_and_loses_only_its_ignored_build_output(self):
        worktree, head = self.worker("52-locked", unignored=True)
        sh(self.box.repo, "git", "worktree", "lock", "--reason", claude_lock(os.getpid(), utc_start(os.getpid())), worktree)
        self.box.pr(52, head, "52-locked")
        # Claude Code writes the lock's start in UTC; the merge must not read it as local time.
        merged = self.box.orch("merge", "--pr", "52", "--sha", head, env=dict(self.box.env, TZ="Asia/Shanghai"))
        self.assertEqual(merged["_exit"], 0, merged)
        local = merged["cleanup"]["worktree"]
        self.assertTrue(local["lock"]["live"], local)
        self.assertEqual((local["worktreeKept"], local["worktreeRemoved"], local["branchDeleted"]), (worktree, None, False))
        pruned = local["buildOutput"]
        self.assertEqual(sorted(p["path"] for p in pruned["paths"]),
                         [os.path.join(worktree, "build"), os.path.join(worktree, "target")])
        self.assertGreaterEqual(pruned["bytes"], 250_000)
        self.assertFalse(os.path.exists(os.path.join(worktree, "target")))
        self.assertFalse(os.path.exists(os.path.join(worktree, "build")))
        for kept in (".build/tracked.txt", ".build/cache.bin", "keep/build/notes.txt", "52-locked.txt", "linked/target/keep.txt"):
            self.assertTrue(os.path.exists(os.path.join(worktree, kept)), kept)
        self.assertTrue(os.path.islink(os.path.join(worktree, "linked", "target")))
        self.assertTrue(self.has_branch("52-locked"))
        self.assertIn("locked claude agent", sh(self.box.repo, "git", "worktree", "list", "--porcelain"))

    def test_a_stale_lock_is_released_and_the_worktree_removed(self):
        gone = subprocess.Popen([sys.executable, "-c", "pass"])
        gone.wait()
        worktree, head = self.worker("53-dead-owner")
        sh(self.box.repo, "git", "worktree", "lock", "--reason", claude_lock(gone.pid, utc_start(os.getpid())), worktree)
        self.box.pr(53, head, "53-dead-owner")
        merged = self.box.orch("merge", "--pr", "53", "--sha", head)
        local = merged["cleanup"]["worktree"]
        self.assertFalse(local["lock"]["live"], local)
        self.assertEqual((local["worktreeRemoved"], local["branchDeleted"]), (worktree, True))
        self.assertFalse(os.path.exists(worktree))

        # A running pid that started after the lock was written is another process.
        reused, _ = self.worker("53-reused-pid")
        sh(self.box.repo, "git", "worktree", "lock", "--reason", claude_lock(os.getpid(), "Mon Jan  5 10:00:00 2026"), reused)
        cleaned = self.box.orch("cleanup", "--branch", "53-reused-pid")
        self.assertEqual(cleaned["_exit"], 0, cleaned)
        self.assertIn("another process", cleaned["lock"]["why"])
        self.assertEqual(cleaned["worktreeRemoved"], reused)
        self.assertFalse(os.path.exists(reused))

    def test_an_unpushed_branch_is_left_alone_even_under_a_live_lock(self):
        worktree, head = self.worker("54-more")
        self.box.write("later.txt", "not pushed\n", cwd=worktree)
        later = self.box.commit("after the PR head", cwd=worktree)
        sh(self.box.repo, "git", "worktree", "lock", "--reason", claude_lock(os.getpid(), utc_start(os.getpid())), worktree)
        self.box.pr(54, head, "54-more")
        merged = self.box.orch("merge", "--pr", "54", "--sha", head)
        self.assertEqual(merged["_exit"], 0, merged)
        self.assertIn("on no remote and in no merged PR", merged["cleanup"]["worktree"]["skipped"])
        self.assertEqual(sh(worktree, "git", "rev-parse", "HEAD"), later)
        self.assertTrue(os.path.isfile(os.path.join(worktree, "target", "debug", "app")))

    def test_the_project_command_runs_only_from_the_default_branch(self):
        _, head = self.worker("57-review")
        self.box.pr(57, head, "57-review")
        marker = os.path.join(self.box.root, "hook.json")
        self.hook_writes(marker)
        sh(self.box.repo, "git", "switch", "-q", "-c", "checking-a-pr")
        merged = self.box.orch("merge", "--pr", "57", "--sha", head, "--no-pull")
        self.assertEqual(merged["_exit"], 0, merged)
        self.assertIn("on checking-a-pr, not main", merged["cleanup"]["project"]["skipped"])
        self.assertFalse(os.path.exists(marker))

    def test_no_cleanup_and_dry_run_touch_nothing(self):
        worktree, head = self.worker("55-keep")
        self.box.pr(55, head, "55-keep")
        marker = os.path.join(self.box.root, "hook.json")
        self.hook_writes(marker)
        planned = self.box.orch("merge", "--pr", "55", "--sha", head, "--dry-run")
        self.assertEqual(planned["_exit"], 0, planned)
        self.assertTrue(planned["cleanup"]["worktree"]["dryRun"])
        self.assertTrue(planned["cleanup"]["project"]["dryRun"])
        skipped = self.box.orch("merge", "--pr", "55", "--sha", head, "--no-cleanup")
        self.assertEqual(skipped["_exit"], 0, skipped)
        self.assertTrue(skipped["merged"])
        self.assertEqual(skipped["cleanup"], {"skipped": "--no-cleanup"})
        self.assertTrue(os.path.isfile(os.path.join(worktree, "target", "debug", "app")))
        self.assertTrue(self.has_branch("55-keep"))
        self.assertFalse(os.path.exists(marker))

        _, fork_head = self.worker("56-fork")
        self.box.pr(56, fork_head, "56-fork")
        state = self.box.state()
        state["prs"]["56"]["isCrossRepository"] = True
        self.box.set_state(state)
        os.remove(os.path.join(self.box.repo, ".orchestrate.json"))
        fork = self.box.orch("merge", "--pr", "56", "--sha", fork_head)
        self.assertIn("in a fork", fork["cleanup"]["worktree"]["skipped"])
        self.assertIsNone(fork["cleanup"]["project"])
        self.assertTrue(self.has_branch("56-fork"))


class WorktreeAndSyncTest(SandboxTest):
    def test_worktree_from_issue_title_is_created_then_reused(self):
        self.box.update(issues={"7": {"number": 7, "title": "Add the login page!", "state": "open"}})
        created = self.box.orch("worktree", "--issue", "7")
        self.assertEqual(created["_exit"], 0, created)
        self.assertEqual(created["branch"], "7-add-the-login-page")
        self.assertEqual(created["path"], os.path.join(self.box.root, "repo-worktrees", "7-add-the-login-page"))
        self.assertTrue(created["created"])
        reused = self.box.orch("worktree", "--issue", "7", "--no-fetch")
        self.assertFalse(reused["created"])
        sh(self.box.repo, "git", "worktree", "lock", "--reason", "initializing", created["path"])
        locked = self.box.orch("worktree", "--issue", "7", "--no-fetch")
        self.assertEqual(locked["_exit"], 1)

    def test_slugs(self):
        self.assertEqual(orch.slugify("Fix: crash on empty input (macOS)"), "fix-crash-on-empty-input-macos")
        self.assertEqual(orch.slugify("登录页"), "issue")
        self.assertLessEqual(len(orch.slugify("word " * 30)), 40)

    def test_sync_merges_main_without_rebasing_and_reports_conflicts(self):
        worktree = self.box.orch("worktree", "--branch", "50-sync")["path"]
        self.box.write("feature.txt", "feature\n", cwd=worktree)
        self.box.commit("feature", cwd=worktree)
        self.box.write("main.txt", "main\n")
        self.box.commit("main moves")
        sh(self.box.repo, "git", "push", "-q", "origin", "main")
        synced = self.box.orch("sync", "--branch", "50-sync")
        self.assertEqual(synced["_exit"], 0, synced)
        self.assertEqual(sh(self.box.repo, "git", "rev-parse", "origin/50-sync"), synced["sha"])
        sh(worktree, "git", "merge-base", "--is-ancestor", "origin/main", "HEAD")

        self.box.write("a.txt", "from branch\n", cwd=worktree)
        self.box.commit("branch edit", cwd=worktree)
        self.box.write("a.txt", "from main\n")
        self.box.commit("main edit")
        sh(self.box.repo, "git", "push", "-q", "origin", "main")
        conflicted = self.box.orch("sync", "--branch", "50-sync")
        self.assertEqual(conflicted["conflicts"], ["a.txt"])
        self.assertEqual(sh(worktree, "git", "status", "--porcelain"), "")


class GatesTest(SandboxTest):
    def thread(self, sha, severity="P1", resolved=False, answered=False):
        root = {"author": {"__typename": "Bot", "login": orch.CODEX_BOT.removesuffix("[bot]")}, "originalCommit": {"oid": sha},
                "path": "x.py", "originalLine": 3, "url": "url", "body": f"**{severity} Badge  Handle empty input**",
                "createdAt": "2026-12-02T00:00:00Z", "pullRequestReview": {"id": sha, "submittedAt": "2026-12-02T00:00:00Z"}}
        return {"id": "thread", "last": {"nodes": [{"body": "ack"}]}, "isResolved": resolved, "comments": {"totalCount": 1 + answered, "nodes": [root]}}

    def test_manual_first_review_and_retry(self):
        head = "f" * 40
        self.box.pr(60, head, "60-x")
        self.box.update(policy={"codexReview": True})

        def gates(*args):
            return self.box.orch("gates", "--pr", "60", *args)

        self.assertEqual(gates()["reviewRound"], 0)
        self.assertEqual(gates("--request-review")["reviewRound"], 1)
        self.assertEqual(gates("--request-review")["reviewRound"], 1)
        self.assertEqual(len(self.box.state()["comments"]["60"]), 1)
        first = self.thread("a" * 40)
        self.box.update(pages=[[first]])
        self.assertEqual(gates()["codex"], "findings")
        first["isResolved"] = True
        first["comments"]["totalCount"] = 2
        self.box.update(pages=[[first]])
        self.assertEqual(gates()["codex"], "second review required")
        self.assertEqual(gates("--request-review")["reviewRound"], 2)
        comments = self.box.state()["comments"]
        comments["60"][1]["created_at"] = "2026-12-03T00:00:00Z"
        self.box.update(comments=comments)
        self.assertEqual(gates("--request-review")["codex"], "pending")
        self.assertEqual(len(self.box.state()["comments"]["60"]), 2)
        second = self.thread(head)
        second["comments"]["nodes"][0]["pullRequestReview"]["submittedAt"] = "2026-12-04T00:00:00Z"
        self.box.update(pages=[[first, second]])
        self.assertEqual(gates()["codex"], "human decision required")

    def test_previous_approval_counts_but_cannot_pass_a_new_head(self):
        head = "f" * 40
        self.box.pr(60, head, "60-x")
        approval = {"user": {"login": orch.CODEX_BOT}, "content": "+1", "created_at": "2026-11-29T00:00:00Z"}
        self.box.update(policy={}, reactions={"60": [approval]})
        result = self.box.orch("gates", "--pr", "60")
        self.assertEqual((result["reviewRound"], result["codex"]), (1, "second review required"))
        result = self.box.orch("gates", "--pr", "60", "--request-review")
        self.assertEqual(result["reviewRound"], 2)
        old = self.thread("a" * 40, "P2", True, True)
        old["last"]["nodes"][0]["body"] = "Tracked in https://github.com/owner/repo/issues/42"
        self.box.update(pages=[[old]])
        result = self.box.orch("gates", "--pr", "60", "--request-review")
        self.assertEqual((result["reviewRound"], result["codex"]), (2, "human decision required"))
        self.assertEqual(len(self.box.state()["comments"]["60"]), 1)

    def test_automatic_review_signals_share_one_round(self):
        head = "f" * 40
        self.box.pr(60, head, "60-x")
        bot = {"login": orch.CODEX_BOT}
        eyes = {"user": bot, "content": "eyes", "created_at": "2026-12-01T00:00:00Z"}
        self.box.update(policy={}, reactions={"60": [eyes]})
        result = self.box.orch("gates", "--pr", "60", "--request-review")
        self.assertEqual((result["reviewRound"], result["codex"]), (1, "pending"))
        self.assertFalse(self.box.state()["comments"])
        state = {"code_review": {"commit_sha": head, "status": "in_progress"}}
        marker = {"user": bot, "body": "<!-- codex-review-state:v1 " + json.dumps(state) + " -->"}
        self.box.update(reactions={}, comments={"60": [marker]})
        self.assertEqual(self.box.orch("gates", "--pr", "60")["reviewRound"], 1)
        self.box.update(reactions={"60": [eyes]}, pages=[[self.thread(head), self.thread(head)]])
        self.assertEqual(self.box.orch("gates", "--pr", "60")["reviewRound"], 1)

    def test_rounds_and_merge_guards(self):
        head = "f" * 40
        self.box.pr(60, head, "60-x")
        def gates(*args):
            return self.box.orch("gates", "--pr", "60", *args)

        def blocked():
            result = self.box.orch("merge", "--pr", "60", "--sha", head)
            self.assertIn("Merge blocked", result["error"])
            self.assertNotIn("merged_with", self.box.state())

        self.box.update(policy={"codexReview": True})
        blocked()
        old = self.thread("a" * 40, resolved=True)
        self.box.update(pages=[[], [old]])
        blocked()
        self.assertEqual(gates("--request-review")["_exit"], 1)
        old["comments"]["totalCount"] = 2
        old["comments"]["nodes"][0]["pullRequestReview"]["submittedAt"] = "2026-11-30T01:00:00Z"
        self.box.update(pages=[[old]])
        self.assertEqual(gates()["codex"], "second review required")
        self.assertEqual(gates("--request-review")["reviewRound"], 2)
        self.assertEqual(gates("--request-review")["codex"], "pending")
        self.assertEqual(len(self.box.state()["comments"]["60"]), 1)
        for severity in ("P0", "P1", "unknown"):
            self.box.update(pages=[[old], [self.thread(head, "P2"), self.thread(head, severity)]])
            self.assertEqual(gates()["codex"], "human decision required")
        blocked()
        critical = self.thread(head, "P1", True, True)
        reply = {"body": "ack", "viewerDidAuthor": True}
        critical["last"]["nodes"] = [reply]
        self.box.update(pages=[[old, critical]])
        blocked()
        reply["body"] = "Human decision: accept this risk"
        self.box.update(pages=[[old, critical]])
        self.assertTrue(gates()["gatesPassed"])
        self.box.update(pages=[[old, self.thread(head, "P2")]])
        self.assertEqual(gates()["codex"], "findings")
        blocked()
        p2 = self.thread(head, "P2", True, True)
        self.box.update(pages=[[old, p2]])
        blocked()
        p2["last"]["nodes"][0]["body"] = "Tracked in https://github.com/owner/repo/issues/42"
        self.box.update(pages=[[old, p2]])
        self.assertTrue(gates()["gatesPassed"])

    def test_no_ci_bypass(self):
        head = "a" * 40
        self.box.pr(60, head, "60-x")
        for bucket in ("fail", "skipping", "pending", "cancel", None):
            checks = [{"bucket": bucket, "name": "test"}] if bucket else []
            self.box.update(checks={"60": checks})
            result = self.box.orch("merge", "--pr", "60", "--sha", head)
            self.assertIn("Merge blocked", result["error"])
        self.assertNotIn("merged_with", self.box.state())

    def test_gate_outcomes(self):
        head = "f" * 40
        self.box.pr(60, head, "60-x")
        self.box.update(checks={})
        none = self.box.orch("gates", "--pr", "60", "--no-checks-grace", "0")
        self.assertEqual((none["ci"], none["gatesPassed"]), ("none", False))
        self.assertIn("no CI checks reported", none["outcome"])

        pending = self.box.orch("gates", "--pr", "60")
        self.assertEqual(pending["outcome"], "pending")

        state_comment = {"user": {"login": orch.CODEX_BOT}, "body": "<!-- codex-review-state:v1 " + json.dumps(
            {"code_review": {"commit_sha": head, "status": "completed", "has_any_findings": False}}) + " -->"}
        self.box.update(policy={}, checks={"60": [{"bucket": "pass", "name": "test", "link": ""}]}, comments={"60": [state_comment]})
        passed = self.box.orch("gates", "--pr", "60")
        self.assertEqual((passed["ci"], passed["codex"], passed["outcome"]), ("passed", "passed", "gates passed"))

        self.box.update(pages=[[], [self.thread(head)]])
        findings = self.box.orch("gates", "--pr", "60")
        self.assertEqual(findings["codex"], "findings")
        self.assertEqual(findings["findings"][0]["severity"], "P1")
        self.assertFalse(findings["gatesPassed"])

        moved = self.box.orch("gates", "--pr", "60", "--sha", "a" * 40)
        self.assertEqual(moved["_exit"], 1)

    def test_pure_gate_rules(self):
        self.assertEqual(orch.ci_status([], 10, 90), "pending")
        self.assertEqual(orch.ci_status([{"bucket": "cancel"}], 0, 90), "failed")
        mixed = [{"bucket": "pass", "name": "UI"}, {"bucket": "skipping", "name": "Rust Core"}]
        self.assertEqual(orch.ci_status(mixed, 0, 90), "passed")
        self.assertFalse(orch.gate_outcome("skipped", "passed")["gatesPassed"])
        self.assertEqual(orch.choose_merge_method(None, {"allow_squash_merge": True}), "squash")
        with self.assertRaises(orch.OrchError):
            orch.choose_merge_method(None, {})


class MilestoneLeftoversBriefTest(SandboxTest):
    def test_milestone_status_draft(self):
        self.box.update(
            milestones=[{"number": 1, "title": "v1"}],
            issues={
                "5": {"number": 5, "title": "Login", "state": "closed", "milestone": 1},
                "6": {"number": 6, "title": "Logout", "state": "open", "milestone": 1},
            },
        )
        self.box.pr(9, "1" * 40, "5-login")
        state = self.box.state()
        state["prs"]["9"].update(state="MERGED", mergedAt="2026-11-29T10:00:00Z", closingIssuesReferences=[{"number": 5}])
        self.box.set_state(state)
        out = os.path.join(self.box.root, "status.md")
        result = self.box.orch("milestone-status", "--milestone", "v1", "--out", out)
        self.assertEqual(result["_exit"], 0, result)
        with open(out) as handle:
            text = handle.read()
        self.assertIn("1 of 2 issues done.", text)
        self.assertIn("- #5 Login (PR #9 merged 2026-11-29). Evidence: <fill in>", text)
        self.assertIn("- #6 Logout. Next step and whose call: <fill in>", text)

    def test_leftovers_lists_processes_running_in_worktrees(self):
        worktree = os.path.join(self.box.root, "repo-worktrees", "70-x")
        sh(self.box.repo, "git", "worktree", "add", "-q", "-b", "70-x", worktree, "origin/main")
        sleeper = subprocess.Popen(["sleep", "30"], cwd=worktree)
        try:
            time.sleep(0.3)
            result = self.box.orch("leftovers")
            self.assertEqual(result["_exit"], 0, result)
            self.assertIn(sleeper.pid, [p["pid"] for p in result["processes"]])
        finally:
            sleeper.send_signal(signal.SIGTERM)
            sleeper.wait()

    @unittest.skipIf(os.path.isdir("/proc/self"), "lsof is used only where /proc is missing")
    def test_leftovers_fails_loudly_when_processes_cannot_be_listed(self):
        fake_bin = os.path.join(self.box.root, "fake-lsof")
        os.mkdir(fake_bin)
        with open(os.path.join(fake_bin, "lsof"), "w") as handle:
            handle.write("#!/bin/sh\necho 'lsof: operation not permitted' >&2\nexit 1\n")
        os.chmod(os.path.join(fake_bin, "lsof"), 0o755)
        self.box.env["PATH"] = fake_bin + os.pathsep + self.box.env["PATH"]
        result = self.box.orch("leftovers")
        self.assertEqual(result["_exit"], 1)
        self.assertIn("Could not list processes", result["error"])

    def test_brief_fills_fixed_fields_and_lists_the_rest(self):
        out = os.path.join(self.box.root, "brief.md")
        result = self.box.orch("brief", "--issue", "7", "--branch", "7-login", "--out", out)
        self.assertEqual(result["_exit"], 0, result)
        with open(out) as handle:
            text = handle.read()
        self.assertIn("gh issue view 7 --repo owner/repo", text)
        self.assertIn("git switch -c 7-login origin/main", text)
        self.assertIn("(A test project)", text)
        self.assertNotIn("<N>", text)
        self.assertTrue(result["unfilled"])


class CodexUsageTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="orch-codex-")

    def tearDown(self):
        shutil.rmtree(self.home, ignore_errors=True)

    def write(self, path, records):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write("".join(json.dumps(r) + "\n" for r in records))

    def test_rollout_by_session_id_and_exec_output_by_path(self):
        session = "01a22893-1049-71e1-8ceb-2d6cf25d8e27"
        self.write(os.path.join(self.home, "sessions", "2026", "11", "30", f"rollout-2026-11-30T02-30-59-{session}.jsonl"), [
            {"timestamp": "2026-11-30T00:00:00Z", "type": "session_meta", "payload": {"id": session}},
            {"timestamp": "2026-11-30T00:00:01Z", "type": "turn_context", "payload": {"model": "gpt-x"}},
            {"timestamp": "2026-11-30T00:00:05Z", "type": "response_item", "payload": {"type": "custom_tool_call"}},
            {"timestamp": "2026-11-30T00:00:09Z", "type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 1000, "cached_input_tokens": 600, "output_tokens": 50, "total_tokens": 1050},
                "last_token_usage": {"input_tokens": 800, "cached_input_tokens": 600, "output_tokens": 20}}}},
        ])
        args = usage.parse_args(["--codex-home", self.home, session])
        conversation = usage.collect(args)["conversations"][0]
        self.assertEqual(conversation["models"], ["gpt-x"])
        self.assertEqual((conversation["input_tokens"], conversation["cache_read_tokens"], conversation["output_tokens"]), (400, 600, 50))
        self.assertEqual((conversation["total_tokens"], conversation["tool_calls"], conversation["last_context_tokens"]), (1050, 1, 800))
        self.assertEqual(conversation["duration_seconds"], 9.0)

        exec_output = os.path.join(self.home, "exec.jsonl")
        self.write(exec_output, [
            {"type": "thread.started", "thread_id": "not-on-disk"},
            {"type": "item.completed", "item": {"type": "command_execution"}},
            {"type": "turn.completed", "usage": {"input_tokens": 300, "cached_input_tokens": 100, "output_tokens": 10}},
        ])
        summary = usage.collect(usage.parse_args(["--codex-home", self.home, exec_output]))["conversations"][0]
        self.assertEqual((summary["conversation_id"], summary["total_tokens"], summary["tool_calls"]), ("not-on-disk", 310, 1))

        # An exec output whose session is on disk is read from the richer rollout.
        self.write(exec_output, [{"type": "thread.started", "thread_id": session}])
        richer = usage.collect(usage.parse_args(["--codex-home", self.home, exec_output]))["conversations"][0]
        self.assertEqual(richer["models"], ["gpt-x"])

        # The session named by ID and by its exec output is counted once.
        both = usage.collect(usage.parse_args(["--codex-home", self.home, session, exec_output]))
        self.assertEqual(len(both["conversations"]), 1)
        self.assertEqual(both["aggregate"]["total_tokens"], 1050)


class ClaudeCodeUsageTest(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="orch-claude-")
        self.project = os.path.join(self.home, "projects", "-work-repo")

    def tearDown(self):
        shutil.rmtree(self.home, ignore_errors=True)

    def write(self, path, records):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as handle:
            handle.write("".join(json.dumps(r) + "\n" for r in records))

    def summary(self, *argv):
        return usage.collect(usage.parse_args(["--claude-config-dir", self.home, *argv]))

    def test_subagent_by_agent_id_counts_each_response_once_and_every_turn(self):
        agent = "a1b2c3d4e5f6a7b8c"
        self.write(os.path.join(self.project, "s-main", "subagents", f"agent-{agent}.jsonl"), [
            claude_record("user", "2026-11-30T00:00:00Z", {"role": "user", "content": "brief"}, True, agentId=agent),
            *claude_turn("m1", "2026-11-30T00:00:05Z", "claude-sonnet-x", (2, 0, 60000, 80),
                         [{"type": "thinking"}, {"type": "tool_use", "id": "t1"}], sidechain=True),
            claude_record("user", "2026-11-30T00:00:06Z", {"role": "user", "content": []}, True),
            *claude_turn("m2", "2026-11-30T00:00:09Z", "claude-sonnet-x", (2, 60000, 5000, 120),
                         [{"type": "tool_use", "id": "t2"}, {"type": "text"}], sidechain=True),
            claude_record("assistant", "2026-11-30T00:00:10Z", {"id": "x", "model": "<synthetic>", "content": [],
                                                               "usage": {"input_tokens": 0, "output_tokens": 0}}, True),
        ])
        conversation = self.summary(agent)["conversations"][0]
        self.assertEqual(conversation["models"], ["claude-sonnet-x"])
        self.assertEqual((conversation["turns"], conversation["tool_calls"]), (2, 2))
        self.assertEqual((conversation["cache_read_tokens"], conversation["cache_write_tokens"], conversation["output_tokens"]),
                         (60000, 65000, 200))
        self.assertEqual(conversation["total_tokens"], 4 + 60000 + 65000 + 200)
        self.assertEqual(conversation["last_context_tokens"], 65002)
        self.assertEqual(conversation["duration_seconds"], 10.0)
        self.assertEqual(self.summary(f"agent-{agent}")["aggregate"]["total_tokens"], conversation["total_tokens"])

    def test_session_by_id_leaves_subagent_records_to_the_subagent(self):
        self.write(os.path.join(self.project, "s-main.jsonl"), [
            *claude_turn("m1", "2026-11-30T00:00:00Z", "claude-opus-x", (1, 10, 0, 5), [{"type": "text"}]),
            *claude_turn("s1", "2026-11-30T00:00:01Z", "claude-haiku-x", (1, 999, 0, 5), [{"type": "tool_use", "id": "t"}], sidechain=True),
        ])
        conversation = self.summary("s-main")["conversations"][0]
        self.assertEqual((conversation["models"], conversation["total_tokens"], conversation["tool_calls"]), (["claude-opus-x"], 16, 0))

    def test_subagent_copies_in_forked_sessions_count_once(self):
        agent = "a1b2c3d4e5f6a7b8c"
        records = [
            claude_record("user", "2026-11-30T00:00:00Z", {"role": "user", "content": "brief"}, True, agentId=agent),
            *claude_turn("m1", "2026-11-30T00:00:05Z", "claude-sonnet-x", (2, 0, 60000, 80),
                         [{"type": "thinking"}, {"type": "tool_use", "id": "t1"}], sidechain=True),
            *claude_turn("m2", "2026-11-30T00:01:00Z", "claude-sonnet-x", (2, 60000, 5000, 120),
                         [{"type": "text"}, {"type": "tool_use", "id": "t2"}], sidechain=True),
            *claude_turn("m3", "2026-11-30T00:02:00Z", "claude-sonnet-x", (2, 65000, 100, 30),
                         [{"type": "tool_use", "id": "t3"}], sidechain=True),
        ]
        original = os.path.join(self.project, "s-main", "subagents", f"agent-{agent}.jsonl")
        self.write(original, records)
        # Sessions forked while the subagent ran keep a copy of its transcript up to the fork,
        # one cut between the two records of response m2.
        self.write(os.path.join(self.project, "s-fork-a", "subagents", f"agent-{agent}.jsonl"), records[:4])
        self.write(os.path.join(self.project, "s-fork-b", "subagents", f"agent-{agent}.jsonl"), records[:2])

        alone = self.summary(original)["conversations"][0]
        merged = self.summary(agent)["conversations"][0]
        self.assertEqual((merged["turns"], merged["tool_calls"], merged["duration_seconds"]), (3, 3, 120.0))
        self.assertEqual(merged["total_tokens"], 6 + 125000 + 65100 + 230)
        self.assertEqual(dict(merged, conversation_id=None), dict(alone, conversation_id=None))

    def test_a_fork_named_with_its_parent_counts_the_copied_records_once(self):
        parent = [
            *claude_turn("m1", "2026-11-30T00:00:00Z", "claude-opus-x", (1, 100, 0, 5), [{"type": "text"}]),
            *claude_turn("m2", "2026-11-30T01:00:00Z", "claude-opus-x", (1, 200, 0, 5),
                         [{"type": "text"}, {"type": "tool_use", "id": "t1"}]),
        ]
        own = [dict(record, sessionId="s-fork") for record in
               claude_turn("f1", "2026-11-30T02:00:00Z", "claude-opus-x", (1, 300, 0, 5), [{"type": "tool_use", "id": "t2"}])]
        self.write(os.path.join(self.project, "s-main.jsonl"), parent)
        # Forked between the two records of response m2.
        self.write(os.path.join(self.project, "s-fork.jsonl"), parent[:-1] + own)

        both = self.summary("--since", "2026-11-30T00:30:00Z", "s-main", "s-fork")
        self.assertEqual([c["total_tokens"] for c in both["conversations"]], [206, 306])
        self.assertEqual((both["aggregate"]["turns"], both["aggregate"]["tool_calls"]), (2, 2))
        fork_first = self.summary("--since", "2026-11-30T00:30:00Z", "s-fork", "s-main")["aggregate"]
        self.assertEqual((fork_first["total_tokens"], fork_first["turns"], fork_first["tool_calls"]), (512, 2, 2))
        # Named alone, a fork still counts what it copied, as the session that went on.
        self.assertEqual(self.summary("--since", "2026-11-30T00:30:00Z", "s-fork")["aggregate"]["total_tokens"], 512)

    def test_missing_targets_name_the_claude_code_folder(self):
        with self.assertRaises(FileNotFoundError) as caught:
            self.summary("nope")
        self.assertIn(os.path.join(self.home, "projects"), str(caught.exception))


class UsageWindowTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="orch-window-")

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def write(self, name, records):
        path = os.path.join(self.dir, name)
        with open(path, "w") as handle:
            handle.write("".join(json.dumps(r) + "\n" for r in records))
        return path

    def collect(self, *argv):
        return usage.collect(usage.parse_args(["--codex-home", self.dir, *argv]))

    def test_pi_session_counts_only_turns_inside_the_window(self):
        def turn(at, tokens):
            return {"type": "message", "timestamp": at, "message": {"role": "assistant", "model": "m",
                    "content": [{"type": "toolCall"}], "usage": {"input": tokens, "output": 1}}}
        path = self.write("pi.jsonl", [
            {"type": "session", "id": "p1", "cwd": self.dir, "timestamp": "2026-11-30T00:00:00Z"},
            turn("2026-11-30T00:10:00Z", 100), turn("2026-11-30T00:20:00Z", 200), turn("2026-11-30T00:30:00Z", 400),
        ])
        windowed = self.collect("--since", "2026-11-30T00:15:00Z", "--until", "2026-11-30T00:25:00Z", path)
        conversation = windowed["conversations"][0]
        self.assertEqual((conversation["turns"], conversation["tool_calls"], conversation["total_tokens"]), (1, 1, 201))
        self.assertEqual(windowed["window"], {"since": "2026-11-30T00:15:00Z", "until": "2026-11-30T00:25:00Z"})
        self.assertEqual(self.collect(path)["aggregate"]["total_tokens"], 703)

    def test_codex_rollout_window_subtracts_the_total_before_it(self):
        def count(at, total_input, cached, output):
            return {"timestamp": at, "type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": total_input, "cached_input_tokens": cached, "output_tokens": output},
                "last_token_usage": {"input_tokens": 10, "cached_input_tokens": 0, "output_tokens": 1}}}}
        path = self.write("rollout.jsonl", [
            {"timestamp": "2026-11-30T00:00:00Z", "type": "session_meta", "payload": {"id": "c1"}},
            count("2026-11-30T00:10:00Z", 1000, 400, 50),
            count("2026-11-30T00:20:00Z", 3000, 2000, 80),
            count("2026-11-30T00:40:00Z", 9000, 7000, 99),
        ])
        conversation = self.collect("--since", "2026-11-30T00:15:00Z", "--until", "2026-11-30T00:30:00Z", path)["conversations"][0]
        self.assertEqual((conversation["input_tokens"], conversation["cache_read_tokens"], conversation["output_tokens"]), (400, 1600, 30))
        self.assertEqual(conversation["conversation_id"], "c1")

    def test_a_window_that_cannot_apply_is_refused(self):
        exec_output = self.write("exec.jsonl", [
            {"type": "thread.started", "thread_id": "not-on-disk"},
            {"type": "turn.completed", "usage": {"input_tokens": 3, "output_tokens": 1}},
        ])
        with self.assertRaises(usage.UsageError):
            self.collect("--since", "2026-11-30T00:00:00Z", exec_output)
        with self.assertRaises(usage.UsageError):
            self.collect("--since", "2026-11-30T01:00:00Z", "--until", "2026-11-30T00:00:00Z", exec_output)


if __name__ == "__main__":
    unittest.main()
