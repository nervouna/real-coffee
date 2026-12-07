import datetime
import json
import os
import pathlib
import stat
import subprocess
import sys
import tempfile
import unittest

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
DRIVER = SCRIPTS_DIR / "driver.py"
STALE_AGE = datetime.timedelta(minutes=91)
FRESH_AGE = datetime.timedelta(hours=1)


def run_git(repo: pathlib.Path, *args: str) -> str:
    res = subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, text=True, check=True
    )
    return res.stdout.strip()


def spec_body(scope: int, acceptance: int, invariants: bool = False) -> str:
    def items(count: int) -> str:
        return "\n".join(["1. item"] + [f"{n}. item" for n in range(2, count + 1)])

    parts = ["## Goal\n\ng\n", "## Context\n\n- c\n"]
    if invariants:
        parts.append("## Invariants\n\n1. i\n")
    parts += [
        f"## Scope\n\n{items(scope)}\n",
        "## Out of scope\n\n- None\n",
        f"## Acceptance\n\n{items(acceptance)}\n",
    ]
    return "\n".join(parts)


class DriverTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self.tmp_obj.name).resolve()
        self.addCleanup(self.tmp_obj.cleanup)
        self.state = self.tmp / "state"
        self.lock = self.state / "real-coffee-dev" / "lock"
        self.remote = self.tmp / "origin.git"
        self.repo = self.tmp / "real-coffee"
        subprocess.run(
            ["git", "init", "--bare", "--initial-branch=main", str(self.remote)],
            check=True,
            capture_output=True,
        )
        subprocess.run(
            ["git", "init", "--initial-branch=main", str(self.repo)],
            check=True,
            capture_output=True,
        )
        run_git(self.repo, "config", "user.email", "test@example.com")
        run_git(self.repo, "config", "user.name", "Test User")
        run_git(self.repo, "remote", "add", "origin", str(self.remote))
        (self.repo / "README.md").write_text("root\n", encoding="utf-8")
        run_git(self.repo, "add", "README.md")
        run_git(self.repo, "commit", "-m", "init")
        run_git(self.repo, "push", "-u", "origin", "main")
        self.labels: list[str] | str = []
        self.checks: list[dict] = []
        self.gh_delay = 0.0
        self.issues: dict[str, dict] = {}
        self.comment_fails = False
        self.prs: list[dict] | str = []
        self.comments = self.tmp / "comments"
        self.comments.mkdir()

    def write_gh(self) -> dict[str, str]:
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir(exist_ok=True)
        data = self.tmp / "gh.json"
        data.write_text(
            json.dumps(
                {
                    "labels": self.labels,
                    "checks": self.checks,
                    "delay": self.gh_delay,
                    "issues": self.issues,
                    "comment_fails": self.comment_fails,
                    "prs": self.prs,
                    "comments": str(self.comments),
                }
            ),
            encoding="utf-8",
        )
        stub = bin_dir / "gh"
        stub.write_text(
            "\n".join(
                [
                    f"#!{sys.executable}",
                    "import json, os, sys, time",
                    f"data = json.loads(open({str(data)!r}).read())",
                    "time.sleep(data['delay'])",
                    "args = sys.argv[1:]",
                    "if args[:2] == ['issue', 'view'] and args[2] in data['issues']:",
                    "    if args[3:] != ['--json', 'body,author']:",
                    "        sys.exit('gh: unexpected ' + ' '.join(args))",
                    "    print(json.dumps(data['issues'][args[2]]))",
                    "elif args[:3] == ['issue', 'comment', '170'] and args[3] == '--body-file' and len(args) == 5:",
                    "    if data['comment_fails']:",
                    "        sys.exit('gh: comment failed')",
                    "    body = open(args[4]).read()",
                    "    open(data['comments'] + '/' + str(os.getpid()), 'w').write(body)",
                    "elif args[:2] == ['pr', 'list']:",
                    "    if args[2:] != ['--state', 'all', '--limit', '1000', '--json', 'headRefName']:",
                    "        sys.exit('gh: unexpected ' + ' '.join(args))",
                    "    if isinstance(data['prs'], str):",
                    "        sys.exit('gh: ' + data['prs'])",
                    "    print(json.dumps(data['prs']))",
                    "elif args[:2] == ['issue', 'view']:",
                    "    if args[2] != '170':",
                    "        sys.exit('gh: wrong issue')",
                    "    if isinstance(data['labels'], str):",
                    "        sys.exit('gh: ' + data['labels'])",
                    "    print(json.dumps({'labels': [{'name': n} for n in data['labels']]}))",
                    "elif args[:1] == ['api']:",
                    "    if args[1] != 'repos/{owner}/{repo}/commits/main/check-runs?per_page=100':",
                    "        sys.exit('gh: unexpected api path ' + args[1])",
                    "    print(json.dumps({'check_runs': data['checks']}))",
                    "else:",
                    "    sys.exit('gh: unexpected ' + ' '.join(args))",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["XDG_STATE_HOME"] = str(self.state)
        return env

    def popen(self, *args: str, env: dict[str, str] | None = None) -> subprocess.Popen[str]:
        return subprocess.Popen(
            [sys.executable, str(DRIVER), *args, "--repo", str(self.repo)],
            env=env if env is not None else self.write_gh(),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def invoke(self, *args: str) -> tuple[int, dict]:
        proc = self.popen(*args)
        out, _ = proc.communicate(timeout=60)
        return proc.returncode, json.loads(out)

    def preflight(self, task: str = "tick", *extra: str) -> tuple[int, dict]:
        return self.invoke("preflight", "--task", task, *extra)

    def race(self, tasks: list[str]) -> list[tuple[int, dict]]:
        env = self.write_gh()
        procs = [self.popen("preflight", "--task", task, env=env) for task in tasks]
        results = []
        for proc in procs:
            out, _ = proc.communicate(timeout=60)
            results.append((proc.returncode, json.loads(out)))
        return results

    def write_lock(self, task: str, age: datetime.timedelta, token: str = "t0") -> None:
        self.lock.parent.mkdir(parents=True, exist_ok=True)
        started = datetime.datetime.now(datetime.timezone.utc) - age
        self.lock.write_text(
            json.dumps({"task": task, "token": token, "started_at": started.isoformat()}),
            encoding="utf-8",
        )

    def write_garbage_lock(self) -> None:
        self.lock.parent.mkdir(parents=True, exist_ok=True)
        self.lock.write_text("not json", encoding="utf-8")

    def read_lock(self) -> dict:
        return json.loads(self.lock.read_text(encoding="utf-8"))

    def test_free_run_takes_the_lock(self) -> None:
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertEqual(out["reason"], "ok")
        self.assertEqual(self.read_lock()["task"], "tick")
        datetime.datetime.fromisoformat(self.read_lock()["started_at"])

    def test_paused_label_stops_the_run_without_taking_the_lock(self) -> None:
        self.labels = ["tracking", "paused"]
        code, out = self.preflight()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "paused")
        self.assertFalse(self.lock.exists())

    def test_paused_label_stops_a_shared_run_too(self) -> None:
        self.labels = ["paused"]
        code, out = self.preflight("review", "--shared")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "paused")

    def test_gh_failure_reading_labels_stops_the_run(self) -> None:
        self.labels = "HTTP 502"
        code, out = self.preflight()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "paused")
        self.assertFalse(self.lock.exists())

    def test_fresh_lock_from_another_task_stops_the_run(self) -> None:
        self.write_lock("other", FRESH_AGE)
        code, out = self.preflight("tick")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "locked")
        self.assertEqual(self.read_lock()["task"], "other")

    def test_fresh_lock_with_shared_goes_on_as_shared_and_keeps_the_lock(self) -> None:
        self.write_lock("other", FRESH_AGE)
        code, out = self.preflight("review", "--shared")
        self.assertEqual(code, 0)
        self.assertIs(out["shared"], True)
        self.assertEqual(self.read_lock()["task"], "other")

    def test_stale_lock_is_replaced(self) -> None:
        self.write_lock("crashed", STALE_AGE)
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertIs(out["stale_lock_replaced"], True)
        self.assertEqual(self.read_lock()["task"], "tick")

    def posted_comments(self) -> list[str]:
        return [path.read_text(encoding="utf-8") for path in self.comments.iterdir()]

    def test_replacing_a_stale_lock_posts_one_comment_with_task_and_start_but_no_token(self) -> None:
        self.write_lock("crashed", STALE_AGE, token="secret-token-value")
        started = self.read_lock()["started_at"]
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertEqual(out["stale_lock"], {"task": "crashed", "started_at": started})
        self.assertIs(out["stale_reported"], True)
        self.assertNotIn("secret-token-value", json.dumps(out))
        comments = self.posted_comments()
        self.assertEqual(len(comments), 1)
        self.assertIn("crashed", comments[0])
        self.assertIn(started, comments[0])
        self.assertNotIn("secret-token-value", comments[0])
        self.assertNotIn(self.read_lock()["token"], comments[0])

    def test_lock_89_minutes_old_still_stops_the_run(self) -> None:
        self.write_lock("other", datetime.timedelta(minutes=89))
        code, out = self.preflight("tick")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "locked")
        self.assertEqual(self.read_lock()["task"], "other")
        self.assertEqual(self.posted_comments(), [])

    def test_failed_comment_post_reports_false_and_the_run_goes_on(self) -> None:
        self.comment_fails = True
        self.write_lock("crashed", STALE_AGE)
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertIs(out["stale_reported"], False)
        self.assertIn("token", out)
        self.assertEqual(self.read_lock()["task"], "tick")
        self.assertEqual(self.posted_comments(), [])

    def test_free_run_posts_nothing(self) -> None:
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertNotIn("stale_reported", out)
        self.assertNotIn("stale_lock", out)
        self.assertEqual(self.posted_comments(), [])

    def test_unreadable_lock_stops_the_run(self) -> None:
        self.write_garbage_lock()
        code, out = self.preflight("tick")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "lock_error")
        self.assertEqual(self.lock.read_text(encoding="utf-8"), "not json")

    def test_unreadable_lock_stops_a_shared_run_too(self) -> None:
        self.write_garbage_lock()
        code, out = self.preflight("review", "--shared")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "lock_error")

    def test_unwritable_state_dir_stops_the_run(self) -> None:
        self.state.write_text("a file, not a directory", encoding="utf-8")
        code, out = self.preflight("tick")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "lock_error")

    def test_concurrent_preflights_exactly_one_takes_the_lock(self) -> None:
        self.gh_delay = 0.4
        for round_index in range(3):
            if self.lock.exists():
                self.lock.unlink()
            tasks = [f"a{round_index}", f"b{round_index}", f"c{round_index}"]
            results = self.race(tasks)
            winners = [i for i, (code, _) in enumerate(results) if code == 0]
            self.assertEqual(len(winners), 1, results)
            self.assertEqual(self.read_lock()["task"], tasks[winners[0]])
            for i, (_, out) in enumerate(results):
                if i != winners[0]:
                    self.assertEqual(out["reason"], "locked")

    def test_concurrent_preflights_racing_for_a_stale_lock_take_it_once(self) -> None:
        self.gh_delay = 0.4
        self.write_lock("crashed", STALE_AGE)
        tasks = ["a", "b", "c"]
        results = self.race(tasks)
        winners = [i for i, (code, _) in enumerate(results) if code == 0]
        self.assertEqual(len(winners), 1, results)
        self.assertEqual(self.read_lock()["task"], tasks[winners[0]])
        self.assertEqual(len(self.posted_comments()), 1)

    def test_finish_from_a_different_task_keeps_the_lock(self) -> None:
        self.write_lock("tick", FRESH_AGE)
        code, _ = self.invoke("finish", "--task", "other", "--token", "t0")
        self.assertNotEqual(code, 0)
        self.assertEqual(self.read_lock()["task"], "tick")

    def test_finish_from_the_holder_removes_the_lock(self) -> None:
        self.write_lock("tick", FRESH_AGE)
        code, _ = self.invoke("finish", "--task", "tick", "--token", "t0")
        self.assertEqual(code, 0)
        self.assertFalse(self.lock.exists())

    def test_finish_with_an_earlier_token_of_the_same_task_keeps_the_replacement(self) -> None:
        self.write_lock("tick", STALE_AGE, token="old")
        code, out = self.preflight("tick")
        self.assertEqual(code, 0)
        self.assertNotEqual(out["token"], "old")
        code, _ = self.invoke("finish", "--task", "tick", "--token", "old")
        self.assertNotEqual(code, 0)
        self.assertEqual(self.read_lock()["token"], out["token"])
        code, _ = self.invoke("finish", "--task", "tick", "--token", out["token"])
        self.assertEqual(code, 0)
        self.assertFalse(self.lock.exists())

    def test_lock_without_a_token_is_unreadable(self) -> None:
        self.lock.parent.mkdir(parents=True, exist_ok=True)
        started = datetime.datetime.now(datetime.timezone.utc) - FRESH_AGE
        self.lock.write_text(
            json.dumps({"task": "tick", "started_at": started.isoformat()}), encoding="utf-8"
        )
        code, out = self.preflight("other")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "lock_error")

    def test_finish_without_a_lock_exits_non_zero(self) -> None:
        code, _ = self.invoke("finish", "--task", "tick", "--token", "t0")
        self.assertNotEqual(code, 0)

    def test_finish_with_an_unreadable_lock_keeps_it(self) -> None:
        self.write_garbage_lock()
        code, _ = self.invoke("finish", "--task", "tick", "--token", "t0")
        self.assertNotEqual(code, 0)
        self.assertTrue(self.lock.exists())

    def test_finish_racing_a_replacement_never_removes_the_new_holders_lock(self) -> None:
        self.gh_delay = 0.4
        self.write_lock("crashed", STALE_AGE)
        env = self.write_gh()
        taker = self.popen("preflight", "--task", "new", env=env)
        finisher = self.popen("finish", "--task", "crashed", "--token", "t0", env=env)
        taker.communicate(timeout=60)
        finisher.communicate(timeout=60)
        self.assertEqual(self.read_lock()["task"], "new")

    def test_failed_check_on_main_gives_main_red(self) -> None:
        self.checks = [
            {"name": "macos", "conclusion": "success"},
            {"name": "ios", "conclusion": "failure"},
        ]
        code, out = self.preflight()
        self.assertEqual(code, 0)
        self.assertIs(out["main_red"], True)
        self.assertEqual(out["main_ci"], {"macos": "success", "ios": "failure"})

    def test_main_ci_is_read_for_the_branch_on_github_not_a_local_ref(self) -> None:
        run_git(self.repo, "update-ref", "-d", "refs/remotes/origin/main")
        self.checks = [{"name": "check", "conclusion": "failure"}]
        _, out = self.preflight()
        self.assertEqual(out["main_ci"], {"check": "failure"})
        self.assertIs(out["main_red"], True)

    def test_green_checks_on_main_are_not_red(self) -> None:
        self.checks = [{"name": "macos", "conclusion": "success"}]
        _, out = self.preflight()
        self.assertIs(out["main_red"], False)

    def test_main_checkout_states(self) -> None:
        _, out = self.preflight("one")
        self.assertEqual(out["main_checkout"], "clean")
        self.lock.unlink()
        (self.repo / "README.md").write_text("changed\n", encoding="utf-8")
        _, out = self.preflight("two")
        self.assertEqual(out["main_checkout"], "dirty")
        self.lock.unlink()
        run_git(self.repo, "checkout", "--", "README.md")
        run_git(self.repo, "switch", "-c", "feature")
        _, out = self.preflight("three")
        self.assertEqual(out["main_checkout"], "other_branch")

    def add_worktree(self, branch: str, age: datetime.timedelta) -> pathlib.Path:
        path = self.tmp / "trees" / branch
        run_git(self.repo, "worktree", "add", "-b", branch, str(path), "main")
        admin = pathlib.Path(run_git(path, "rev-parse", "--absolute-git-dir"))
        stamp = (datetime.datetime.now() - age).timestamp()
        os.utime(admin, (stamp, stamp))
        return path

    def stalled(self) -> tuple[dict, list | None]:
        _, out = self.preflight()
        return out, out["stalled_dispatches"]

    def test_old_worktree_without_a_pr_is_stalled(self) -> None:
        path = self.add_worktree("worktree-agent-a1", datetime.timedelta(hours=2))
        out, listed = self.stalled()
        self.assertIs(out["stalled"], True)
        self.assertEqual(len(listed), 1)
        self.assertEqual(listed[0]["path"], str(path.resolve()))
        self.assertEqual(listed[0]["branch"], "worktree-agent-a1")
        self.assertIn(listed[0]["age_minutes"], range(119, 123))
        self.assertEqual(listed[0]["last_commit"], run_git(path, "log", "-1", "--format=%cI"))

    def test_worktree_with_a_pr_in_any_state_is_not_stalled(self) -> None:
        for name in ("open", "closed", "merged"):
            self.add_worktree(f"1-{name}", datetime.timedelta(hours=2))
        self.prs = [{"headRefName": f"1-{name}"} for name in ("open", "closed", "merged")]
        out, listed = self.stalled()
        self.assertEqual(listed, [])
        self.assertIs(out["stalled"], False)

    def test_worktree_under_90_minutes_is_not_stalled(self) -> None:
        self.add_worktree("2-young", datetime.timedelta(minutes=30))
        self.add_worktree("3-edge", datetime.timedelta(minutes=89))
        _, listed = self.stalled()
        self.assertEqual(listed, [])

    def test_worktree_past_90_minutes_is_stalled_when_only_another_branch_has_a_pr(self) -> None:
        self.add_worktree("4-old", datetime.timedelta(minutes=91))
        self.prs = [{"headRefName": "other"}]
        _, listed = self.stalled()
        self.assertEqual([entry["branch"] for entry in listed], ["4-old"])

    def test_main_checkout_is_never_stalled(self) -> None:
        stamp = (datetime.datetime.now() - datetime.timedelta(hours=5)).timestamp()
        os.utime(self.repo / ".git", (stamp, stamp))
        _, listed = self.stalled()
        self.assertEqual(listed, [])

    def test_gh_failure_gives_null_and_the_run_goes_on(self) -> None:
        self.add_worktree("5-old", datetime.timedelta(hours=2))
        self.prs = "boom"
        code, out = self.preflight()
        self.assertEqual(code, 0)
        self.assertIsNone(out["stalled_dispatches"])
        self.assertIs(out["stalled"], False)

    def test_stalled_never_stops_the_run(self) -> None:
        self.add_worktree("6-old", datetime.timedelta(hours=2))
        code, out = self.preflight()
        self.assertEqual(code, 0)
        self.assertIn("token", out)

    def set_issue(self, number: str, body: str, author: str = "nervouna") -> None:
        self.issues[number] = {"body": body, "author": {"login": author}}

    def spec_check(self, number: str = "9") -> tuple[int, dict]:
        return self.invoke("spec-check", "--issue", number)

    def test_spec_within_limits_passes_with_counts(self) -> None:
        body = spec_body(scope=4, acceptance=6)
        self.set_issue("9", body)
        code, out = self.spec_check()
        self.assertEqual(code, 0)
        self.assertEqual(out["scope_items"], 4)
        self.assertEqual(out["acceptance_items"], 6)
        self.assertEqual(out["body_length"], len(body))
        self.assertEqual(out["reason"], "ok")

    def test_scope_over_limit_fails_naming_scope(self) -> None:
        self.set_issue("9", spec_body(scope=5, acceptance=1))
        code, out = self.spec_check()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "oversized")
        self.assertEqual(out["over_limit"], ["Scope"])
        self.assertEqual(out["scope_items"], 5)

    def test_acceptance_over_limit_fails_naming_acceptance(self) -> None:
        self.set_issue("9", spec_body(scope=1, acceptance=7))
        code, out = self.spec_check()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["over_limit"], ["Acceptance"])

    def test_both_over_limit_are_named(self) -> None:
        self.set_issue("9", spec_body(scope=5, acceptance=7))
        code, out = self.spec_check()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["over_limit"], ["Scope", "Acceptance"])

    def test_missing_required_section_fails_naming_it(self) -> None:
        body = spec_body(scope=1, acceptance=1).replace("## Out of scope\n\n- None\n\n", "")
        self.set_issue("9", body)
        code, out = self.spec_check()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "missing_section")
        self.assertEqual(out["missing_sections"], ["Out of scope"])

    def test_invariants_section_is_optional(self) -> None:
        body = spec_body(scope=1, acceptance=1, invariants=True)
        self.set_issue("9", body)
        code, _ = self.spec_check()
        self.assertEqual(code, 0)

    def test_other_author_fails(self) -> None:
        self.set_issue("9", spec_body(scope=1, acceptance=1), author="someone-else")
        code, out = self.spec_check()
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "wrong_author")
        self.assertEqual(out["author"], "someone-else")

    def test_nested_items_do_not_count(self) -> None:
        body = spec_body(scope=1, acceptance=1).replace(
            "1. item\n\n## Out",
            "1. item\n   1. nested\n   2. nested\n   - bullet\n\n## Out",
        )
        self.set_issue("9", body)
        code, out = self.spec_check()
        self.assertEqual(code, 0)
        self.assertEqual(out["scope_items"], 1)

    def test_numbered_lines_and_headings_in_code_fences_do_not_count(self) -> None:
        fence = "```\n1. a\n2. b\n3. c\n4. d\n5. e\n## Acceptance\n```\n"
        body = spec_body(scope=1, acceptance=1).replace("1. item\n\n## Out", f"1. item\n{fence}\n## Out")
        self.set_issue("9", body)
        code, out = self.spec_check()
        self.assertEqual(code, 0)
        self.assertEqual(out["scope_items"], 1)
        self.assertEqual(out["acceptance_items"], 1)

    def test_item_count_stops_at_the_next_heading(self) -> None:
        body = spec_body(scope=2, acceptance=1).replace(
            "## Out of scope\n\n- None", "## Out of scope\n\n1. a\n2. b\n3. c\n4. d\n5. e"
        )
        self.set_issue("9", body)
        code, out = self.spec_check()
        self.assertEqual(code, 0)
        self.assertEqual(out["scope_items"], 2)

    def test_gh_failure_fails_closed(self) -> None:
        code, out = self.spec_check("404")
        self.assertNotEqual(code, 0)
        self.assertEqual(out["reason"], "gh_error")

    def test_spec_check_does_not_touch_the_lock(self) -> None:
        self.set_issue("9", spec_body(scope=1, acceptance=1))
        self.spec_check()
        self.assertFalse(self.lock.exists())

    def fenced_scope(self, block: str) -> dict:
        body = spec_body(scope=1, acceptance=1).replace("1. item\n\n## Out", f"1. item\n{block}\n## Out")
        self.set_issue("9", body)
        return self.spec_check()[1]

    def test_longer_fence_is_not_closed_by_a_shorter_inner_fence(self) -> None:
        out = self.fenced_scope("````\n```\n1. a\n2. b\n3. c\n4. d\n5. e\n````\n")
        self.assertEqual(out["scope_items"], 1)
        self.assertEqual(out["reason"], "ok")

    def test_tilde_fence_stays_open_past_a_backtick_fence(self) -> None:
        out = self.fenced_scope("~~~\n```\n1. a\n2. b\n3. c\n4. d\n5. e\n~~~\n")
        self.assertEqual(out["scope_items"], 1)
        self.assertEqual(out["reason"], "ok")

    def test_closing_fence_followed_by_text_does_not_close(self) -> None:
        out = self.fenced_scope("```\n``` text\n1. a\n2. b\n3. c\n4. d\n5. e\n```\n")
        self.assertEqual(out["scope_items"], 1)
        self.assertEqual(out["reason"], "ok")


if __name__ == "__main__":
    unittest.main()
