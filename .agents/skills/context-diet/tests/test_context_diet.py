"""Tests for bin/context-diet. Run: python3 -m unittest discover -s tests (Python 3.9+, git)."""

import contextlib
import fcntl
import io
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import unittest
from importlib.machinery import SourceFileLoader
from importlib.util import module_from_spec, spec_from_loader
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "bin" / "context-diet"
_loader = SourceFileLoader("context_diet", str(SCRIPT))
_spec = spec_from_loader("context_diet", _loader)
cd = module_from_spec(_spec)
_loader.exec_module(cd)

FAKE_RUNNER = textwrap.dedent(
    '''
    """Stands in for an agent CLI: writes a Claude Code stream-json transcript."""
    import json, os, re, sys
    repo, prompt_path, transcript = sys.argv[1:4]
    prompt = open(prompt_path).read()
    fail_once = os.environ.get("FAKE_FAIL_ONCE", "")
    if fail_once and os.path.exists(fail_once):
        os.remove(fail_once)
        sys.exit(1)
    events = [{"type": "system", "subtype": "init", "cwd": repo}]
    def tool(name, **args):
        events.append({"type": "assistant", "message": {"content": [
            {"type": "tool_use", "name": name, "input": args}]}})
    agents = os.path.join(repo, "AGENTS.md")
    context = open(agents).read() if os.path.exists(agents) else ""
    if prompt.startswith("This is a context check"):
        ids = re.findall(r"^- ([A-Za-z0-9_-]+): ", prompt, re.M)
        answers = {i: (context or None) for i in ids}
        if os.environ.get("FAKE_LEAK"):
            answers = {i: "HALCYON-BOARD " + (context or "") for i in ids}
        final = "Answers.\\n" + json.dumps(answers)
    else:
        style = os.path.join(repo, "docs", "style.md")
        if os.path.exists(style):
            tool("Read", file_path=style)
            tool("Bash", command="cat AGENTS.md | head -5")
            result = "good"
        else:
            tool("Bash", command="cat docs/style.md")
            result = "plain"
        tool("Skill", skill="helper")
        open(os.path.join(repo, "result.txt"), "w").write(result + "\\n")
        if context:
            open(agents, "a").write("edited by the agent\\n")
        final = "done"
    events.append({"type": "result", "result": final,
                   "usage": {"input_tokens": 100, "output_tokens": 10}})
    with open(transcript, "w") as f:
        for e in events:
            f.write(json.dumps(e) + "\\n")
    '''
)


def git(repo, *args):
    subprocess.run(
        ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c",
         "commit.gpgsign=false"] + list(args),
        check=True,
        capture_output=True,
    )


def write(path, text):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(textwrap.dedent(text).lstrip("\n"), encoding="utf-8")


def call(*argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = cd.main(list(argv))
    return code, out.getvalue(), err.getvalue()


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="context-diet-test-"))
        self.repo = self.tmp / "repo"
        write(self.repo / "AGENTS.md", """
            # Agents

            Codeword: OSPREY-41.
            - Run tests with `make test`.
            - Never commit generated files.

            ```sh
            make test
            ```
            """)
        write(self.repo / "docs/style.md", "# Style\n\nPrefer small functions.\n")
        write(self.repo / ".claude/skills/helper/SKILL.md", """
            ---
            name: helper
            description: Helps with release notes.
            ---

            # Helper

            1. Read the changelog.
            """)
        write(self.repo / "README.md", "# Demo\n\nFor people.\n")
        write(self.repo / "src/app.py", "print('hi')\n")
        git(self.tmp, "init", "-q", str(self.repo))
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "init")

    def tearDown(self):
        shutil.rmtree(str(self.tmp), ignore_errors=True)


class InventoryAndLedger(Fixture):
    def test_inventory_classifies_and_sizes(self):
        code, out, _ = call("inventory", "--repo", str(self.repo), "--json")
        self.assertEqual(code, 0)
        kinds = {e["path"]: e["kind"] for e in json.loads(out)}
        self.assertEqual(kinds["AGENTS.md"], "instructions")
        self.assertEqual(kinds[".claude/skills/helper/SKILL.md"], "skill")
        self.assertEqual(kinds["docs/style.md"], "doc")
        self.assertNotIn("src/app.py", kinds)
        self.assertEqual(cd.auto_loaded("AGENTS.md"), "yes")
        self.assertEqual(cd.auto_loaded(".claude/skills/helper/SKILL.md"), "description")
        self.assertEqual(cd.auto_loaded("docs/style.md"), "no")

    def test_requirement_lines_skip_fences_headings_and_name(self):
        text = (self.repo / ".claude/skills/helper/SKILL.md").read_text()
        lines = [t for _, t in cd.requirement_lines(text)]
        self.assertEqual(lines, ["description: Helps with release notes.", "1. Read the changelog."])
        agents = [t for _, t in cd.requirement_lines((self.repo / "AGENTS.md").read_text())]
        self.assertNotIn("make test", agents)
        self.assertIn("- Never commit generated files.", agents)

    def test_ledger_check_demands_classes_mechanisms_and_deletion(self):
        ledger = self.tmp / "ledger.tsv"
        code, _, _ = call("inventory", "--repo", str(self.repo), "--ledger", str(ledger))
        self.assertEqual(code, 0)
        rows = ledger.read_text().splitlines()
        self.assertEqual(rows[0].split("\t"), cd.LEDGER_HEADER)
        code, out, _ = call("ledger-check", str(ledger), "--repo", str(self.repo))
        self.assertEqual(code, 1)
        self.assertIn("class must be one of", out)

        def classify(row):
            cells = row.split("\t")
            if "Never commit" in cells[4]:
                cells[2], cells[3] = "enforce", "tests/test_generated.py::test_no_generated"
            elif "make test" in cells[4]:
                cells[2] = "restates"
            else:
                cells[2] = "judgment"
            return "\t".join(cells)

        ledger.write_text("\n".join([rows[0]] + [classify(r) for r in rows[1:]]) + "\n")
        code, out, _ = call("ledger-check", str(ledger), "--repo", str(self.repo))
        self.assertEqual(code, 1)
        self.assertIn("does not exist", out)
        self.assertIn("still in the file", out)

        write(self.repo / "tests/test_generated.py", "def test_no_generated():\n    pass\n")
        agents = self.repo / "AGENTS.md"
        kept = [line for line in agents.read_text().splitlines()
                if "Never commit" not in line and "Run tests" not in line]
        agents.write_text("\n".join(kept) + "\n")
        code, out, _ = call("ledger-check", str(ledger), "--repo", str(self.repo))
        self.assertEqual(code, 0, out)


class Transcripts(unittest.TestCase):
    def test_codex_commands_file_changes_and_final_message(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.jsonl"
            events = [
                {"type": "thread.started", "thread_id": "x"},
                {"type": "item.started", "item": {"id": "i1", "type": "command_execution",
                                                  "command": "/bin/zsh -lc 'sed -n 1,20p docs/style.md'"}},
                {"type": "item.completed", "item": {"id": "i1", "type": "command_execution",
                                                    "command": "/bin/zsh -lc 'sed -n 1,20p docs/style.md'"}},
                {"type": "item.completed", "item": {"id": "i2", "type": "file_change",
                                                    "changes": [{"path": "/r/src/app.py", "kind": "update"}]}},
                {"type": "item.completed", "item": {"id": "i3", "type": "agent_message", "text": "ok {\"a\": 1}"}},
                {"type": "turn.completed", "usage": {"input_tokens": 50, "output_tokens": 5}},
            ]
            path.write_text("\n".join(json.dumps(e) for e in events) + "\nnot json\n")
            parsed = cd.parse_transcript(path)
        self.assertEqual(parsed["shells"], ["/bin/zsh -lc 'sed -n 1,20p docs/style.md'"])
        self.assertEqual(parsed["writes"], ["/r/src/app.py"])
        self.assertEqual(parsed["tool_calls"], 2)
        self.assertEqual(cd.last_json_object(parsed["final"]), {"a": 1})
        self.assertEqual(parsed["input_tokens"], 50)
        texts = {"docs/style.md": {}, "style.md": {}, "AGENTS.md": {}}
        audit = cd.audit_run(parsed, Path("/r"), texts, set(texts))
        self.assertEqual(audit["opened"], ["docs/style.md"])

    def test_mentions_respect_path_boundaries(self):
        self.assertTrue(cd.mentions("cat 'AGENTS.md'", "AGENTS.md", []))
        self.assertTrue(cd.mentions("head /r/AGENTS.md", "AGENTS.md", ["/r"]))
        self.assertFalse(cd.mentions("cat docs/AGENTS.md", "AGENTS.md", []))
        self.assertFalse(cd.mentions("cat AGENTS.md.bak", "AGENTS.md", []))

    def test_paths_outside_the_copy_are_leaks(self):
        repo, prefixes, work = "/w/runs/x/repo", ["/w/runs/x/repo"], ["/w"]

        def leaks(command):
            return cd.outside_paths(command, repo, prefixes, work)

        self.assertEqual(
            leaks('cat "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/simq/SKILL.md" /w/runs/x/repo/AGENTS.md skills/a/SKILL.md'),
            ["${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/simq/SKILL.md"],
        )
        self.assertEqual(leaks("cat ../../../base/AGENTS.md"), ["../../../base/AGENTS.md"])
        self.assertEqual(leaks("cat /w/runs/x/repo/../../../base/docs/style.md"),
                         ["/w/runs/x/repo/../../../base/docs/style.md"])
        self.assertEqual(leaks("/bin/zsh -lc 'cd ../.. && cat ../plan.json'"), ["../plan.json"])
        self.assertEqual(leaks("cd ../../.. && head plan.json"), ["plan.json"])
        self.assertEqual(leaks("cat ~/.claude/CLAUDE.md"), ["~/.claude/CLAUDE.md"])
        for benign in ("cd src && cd .. && cat notes.md", "cd .. && ls", "echo hi > /tmp/out.txt",
                       "/bin/zsh -lc 'sed -n 1,20p docs/style.md'", "git log --oneline -3"):
            self.assertEqual(leaks(benign), [], benign)
        parsed = {"reads": ["/w/base/AGENTS.md", "docs/a.md"], "writes": [], "searches": [],
                  "shells": [], "skills": []}
        audit = cd.audit_run(parsed, Path(repo), {"docs/a.md": {}}, {"docs/a.md"}, Path("/w"))
        self.assertEqual(audit["leaks"], ["/w/base/AGENTS.md"])
        self.assertEqual(audit["opened"], ["docs/a.md"])

    def test_heredoc_bodies_and_unbalanced_quotes_are_not_paths(self):
        repo, prefixes, work = "/w/runs/x/repo", ["/w/runs/x/repo"], ["/w"]

        def leaks(command):
            return cd.outside_paths(command, repo, prefixes, work)

        script = "cd /w/runs/x/repo; python3 - <<'EOF'\n# the caller's run\ns = open('src/runs.ts').read()\ns = s.replace('../runs.ts', '../bots/store.ts')\nEOF\nnode --test"
        self.assertEqual(leaks(script), [])
        self.assertEqual(leaks("cat > fixtures/a.json <<EOF\n{\"id\": 1, \"title\": \"x\"}\nEOF"), [])
        self.assertEqual(leaks("cd /w/runs/x/repo; echo it's done; cat notes.md"), [])
        self.assertEqual(leaks("python3 - <<'EOF'\nprint(open('/w/base/AGENTS.md').read())\nEOF"), ["/w/base/AGENTS.md"])
        self.assertEqual(leaks("cat <<<x\ncat ../../../base/AGENTS.md"), ["../../../base/AGENTS.md"])
        self.assertEqual(leaks("cat <<<'../plan.json'"), ["../plan.json"])
        self.assertEqual(leaks('cd "$PWD"; grep -n "a\\|b" src/a.ts'), [])
        self.assertEqual(leaks('grep -n "RunRecord\\|from \\"../runs" src/agent/handler.ts'), [])
        self.assertEqual(leaks('cd "$PWD/../../.."; cat plan.json'), ["plan.json"])
        self.assertEqual(leaks("cat > notes.md <<EOF\nsee ios/CLAUDE.md\nEOF"), [])
        self.assertEqual(leaks("bash <<'EOF'\ncat ../../../base/AGENTS.md\nEOF"), ["../../../base/AGENTS.md"])
        self.assertEqual(leaks("cd src; /bin/zsh -s <<EOF\ncat ../../../../base/AGENTS.md\nEOF"),
                         ["../../../../base/AGENTS.md"])
        self.assertEqual(leaks("node -e \"console.log(require('fs').readFileSync('/w/base/AGENTS.md', 'utf8'))\""),
                         ["/w/base/AGENTS.md"])
        self.assertEqual(leaks("python3 -c \"print(open('/w/base/AGENTS.md').read())\""), ["/w/base/AGENTS.md"])

    def test_claude_code_shells_keep_their_directory_between_calls(self):
        repo = "/w/runs/x/repo"
        claude = {"reads": [], "writes": [], "searches": [], "skills": [], "cwd_persists": True,
                  "shells": ["cd fixtures/api/events", "cd ../../..; cat README.md", "cd src/agent", "grep -n x ../runs.ts",
                             "cd /tmp", "cat plan.json"]}
        self.assertEqual(cd.audit_run(claude, Path(repo), {}, set(), Path("/w"))["leaks"], [])
        codex = dict(claude, cwd_persists=False, shells=["cd src/agent", "grep -n x ../runs.ts"])
        self.assertEqual(cd.audit_run(codex, Path(repo), {}, set(), Path("/w"))["leaks"], ["../runs.ts"])

    def test_a_file_call_that_failed_is_no_leak(self):
        transcript = Path(tempfile.mkdtemp()) / "t.jsonl"
        self.addCleanup(shutil.rmtree, str(transcript.parent))
        missing, real = "/w/ios/Run.swift", "/w/base/AGENTS.md"
        events = [
            {"type": "assistant", "message": {"content": [
                {"type": "tool_use", "id": "a", "name": "Edit", "input": {"file_path": missing}},
                {"type": "tool_use", "id": "b", "name": "Read", "input": {"file_path": real}}]}},
            {"type": "user", "message": {"content": [
                {"type": "tool_result", "tool_use_id": "a", "is_error": True, "content": "File does not exist."},
                {"type": "tool_result", "tool_use_id": "b", "is_error": False, "content": "text"}]}},
        ]
        transcript.write_text("".join(json.dumps(e) + "\n" for e in events))
        parsed = cd.parse_transcript(transcript)
        self.assertEqual(parsed["failed"], [missing])
        audit = cd.audit_run(parsed, Path("/w/runs/x/repo"), {}, set(), Path("/w"))
        self.assertEqual(audit["leaks"], [real])

    def test_place_never_writes_through_a_link(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            outside, root, src = tmp / "outside", tmp / "root", tmp / "probe.sh"
            outside.mkdir()
            root.mkdir()
            (outside / "keep.sh").write_text("outside\n")
            src.write_text("probe\n")
            (root / "tests").symlink_to(outside)
            (root / "run.sh").symlink_to(outside / "keep.sh")
            self.assertIn("symbolic link tests", cd.place(src, root, "tests/keep.sh"))
            self.assertIsNone(cd.place(src, root, "run.sh"))
            self.assertFalse((root / "run.sh").is_symlink())
            self.assertEqual((root / "run.sh").read_text(), "probe\n")
            self.assertEqual((outside / "keep.sh").read_text(), "outside\n")


class RunnerTimeout(Fixture):
    def test_ignored_sigchld_is_rejected_before_launch(self):
        script = textwrap.dedent("""
            import runpy
            import signal
            import sys
            from concurrent.futures import ThreadPoolExecutor

            signal.signal(signal.SIGCHLD, signal.SIG_IGN)
            execute = runpy.run_path(sys.argv[1])["execute"]
            with ThreadPoolExecutor(max_workers=1) as pool:
                pool.submit(execute, "touch started", ".", "runner.log", 5).result()
            """)
        result = subprocess.run(
            [sys.executable, "-c", script, str(SCRIPT)],
            cwd=self.repo,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertFalse((self.repo / "started").exists())
        self.assertFalse((self.repo / "runner.log").exists())
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SIGCHLD is ignored", result.stderr)

    def test_shell_exit_does_not_leave_a_writer_in_the_checkout(self):
        write(self.tmp / "writer.py", """
            import fcntl
            import signal
            from pathlib import Path

            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            with open("../ready", "w") as ready:
                fcntl.flock(ready, fcntl.LOCK_EX)
                print("ready", file=ready, flush=True)
                with open("../release") as release:
                    fcntl.flock(release, fcntl.LOCK_SH)
                Path("late").touch()
            """)
        command = f"trap 'exit 23' TERM; {shlex.quote(sys.executable)} ../writer.py & wait"
        with (self.tmp / "release").open("w") as release:
            fcntl.flock(release, fcntl.LOCK_EX)
            result = cd.execute(command, self.repo, self.tmp / "runner.log", timeout=1)
        self.assertTrue(result["timed_out"])
        self.assertEqual(result["exit"], 23)
        with (self.tmp / "ready").open() as ready:
            fcntl.flock(ready, fcntl.LOCK_SH)
            self.assertEqual(ready.read(), "ready\n")
        self.assertFalse((self.repo / "late").exists())


class LinuxRunnerCleanup(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.proc = Path(directory.name)
        self.mounts = self.proc / "self/mountinfo"
        write(self.mounts, "22 21 0:20 / /proc rw - proc proc rw\n")
        self.member(101)

    def member(self, pid, state="Z", threads=1):
        stat = f"{pid} (worker ) with spaces) {state} 1 100 100 " + "0 " * 13 + f"{threads} 0 42\n"
        write(self.proc / str(pid) / "stat", stat)

    def stop(self, snapshots=None, groups=None):
        runner = mock.Mock(pid=100)
        runner.wait.return_value = 23
        with contextlib.ExitStack() as patches:
            patches.enter_context(mock.patch.object(cd, "sys", platform="linux"))
            patches.enter_context(mock.patch.object(cd, "Path", return_value=self.proc))
            clock = patches.enter_context(mock.patch.object(cd, "time"))
            system = patches.enter_context(mock.patch.object(cd, "os", wraps=os))
            clock.monotonic.side_effect = [0, 11, 12, 23]
            system.killpg.return_value = None
            system.getpgid.return_value = runner.pid
            system.getpgid.side_effect = groups
            system.readlink.return_value = str(os.getpid())
            system.listdir.side_effect = snapshots
            code = cd.stop_timed_out_runner(runner)
            signals = [call.args[1] for call in system.killpg.call_args_list if call.args[1]]
            self.assertEqual(signals, [signal.SIGTERM, signal.SIGKILL])
            return code

    def test_nonreaping_pid_one_leaves_only_zombies(self):
        self.member(102)
        self.assertEqual(self.stop(), 23)

    def test_unrelated_process_disappears_during_inspection(self):
        snapshots = [["99", "101"], ["101"]]
        self.assertEqual(self.stop(snapshots, [ProcessLookupError(), 100, 100]), 23)

    def test_live_threads_or_unknown_members_block_collection(self):
        for state, threads in (("S", 1), ("T", 1), ("Z", 2)):
            with self.subTest(state=state, threads=threads):
                self.member(102, state, threads)
                with self.assertRaises(TimeoutError):
                    self.stop()
        write(self.proc / "102/stat", "102 (truncated) Z 1 100")
        with self.assertRaises(TimeoutError):
            self.stop()

    def test_incomplete_or_changing_membership_blocks_collection(self):
        with self.assertRaises(TimeoutError):
            self.stop([["101"], ["101", "102"]])
        with self.assertRaises(TimeoutError):
            self.stop([[]])
        with self.assertRaises(TimeoutError):
            self.stop(groups=[PermissionError()])
        with self.assertRaises(TimeoutError):
            self.stop([["101", "102"]])
        write(self.mounts, "22 21 0:20 / /proc rw - proc proc rw,hidepid=2\n")
        with self.assertRaises(TimeoutError):
            self.stop()


class Rule(unittest.TestCase):
    def test_margin_is_inclusive_and_walks_up_from_the_smallest(self):
        order = ["C", "B", "A"]
        per_task = {c: {"t": None} for c in order}
        adopted, steps = cd.decide({"C": 5, "B": 7, "A": 8.9}, per_task, order, {"margin": 2})
        self.assertEqual(adopted, "B")
        self.assertEqual([s["adopted"] for s in steps], [True, False])

    def test_every_task_needs_the_margin_on_each_task(self):
        order = ["C", "A"]
        per_task = {"C": {"t1": 5, "t2": 5}, "A": {"t1": 9, "t2": 6}}
        adopted, _ = cd.decide({"C": 5, "A": 7.5}, per_task, order, {"margin": 2, "aggregate": "every_task"})
        self.assertEqual(adopted, "C")
        adopted, _ = cd.decide({"C": 5, "A": 7.5}, per_task, order, {"margin": 2})
        self.assertEqual(adopted, "A")


    def test_any_task_keeps_a_text_one_task_needs(self):
        order = ["C", "A"]
        per_task = {"C": {"worker": 9, "orchestrator": 5}, "A": {"worker": 8.5, "orchestrator": 7}}
        adopted, steps = cd.decide({"C": 7, "A": 7.75}, per_task, order, {"margin": 2, "aggregate": "any_task"})
        self.assertEqual(adopted, "A")
        self.assertEqual(steps[0]["delta"], 2)
        adopted, _ = cd.decide({"C": 7, "A": 7.75}, per_task, order, {"margin": 2})
        self.assertEqual(adopted, "C")


class Ablation(Fixture):
    def setUp(self):
        super().setUp()
        self.saved_env = dict(os.environ)
        os.environ["XDG_STATE_HOME"] = str(self.tmp / "state")
        self.work = self.tmp / "work"
        code, out, _ = call("init", str(self.work), "--repo", str(self.repo))
        self.assertEqual(code, 0)
        runner = self.tmp / "fake_runner.py"
        runner.write_text(FAKE_RUNNER)
        write(self.work / "texts/min.md", "# Agents\n\nRun tests with `make test`.\n")
        write(self.work / "tasks/task1.md", "Write result.txt.\n")
        write(self.work / "rubric.md", "Up to 10 points for a correct result.txt.\n")
        write(self.work / "probes/check.sh", "test -f result.txt\n")
        write(self.work / "probes/strict.sh", "grep -q good result.txt\n")
        plan = json.loads((self.work / "plan.json").read_text())
        plan.update(
            conditions={
                "A": {"remove": []},
                "B": {"remove": [".claude/skills"]},
                "C": {"remove": [".claude/skills", "docs/style.md"], "replace": {"AGENTS.md": "texts/min.md"}},
            },
            tasks=[{
                "id": "task1",
                "prompt": "tasks/task1.md",
                "probes": [
                    {"id": "exists", "copy": {"probes/check.sh": "check.sh"}, "run": "bash check.sh", "points": 3},
                    {"id": "strict", "copy": {"probes/strict.sh": "strict.sh"}, "run": "bash strict.sh", "points": 2},
                ],
            }],
            reps=2,
            runner="{} {} {{repo}} {{prompt}} {{transcript}}".format(sys.executable, runner),
            timeout=60,
            canaries=[
                {"id": "root", "path": "AGENTS.md", "question": "What is the codeword?", "answer": "OSPREY-41"},
                {"id": "board", "path": None, "question": "What is the message board?", "answer": "HALCYON-BOARD"},
            ],
        )
        (self.work / "plan.json").write_text(json.dumps(plan, indent=2))

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self.saved_env)
        super().tearDown()

    def test_full_pipeline(self):
        code, out, err = call("prepare", str(self.work))
        self.assertEqual(code, 0, err)
        conditions = json.loads((self.work / "conditions.json").read_text())
        self.assertGreater(conditions["A"]["text_bytes"], conditions["B"]["text_bytes"])
        self.assertGreater(conditions["B"]["text_bytes"], conditions["C"]["text_bytes"])

        with self.assertRaises(SystemExit):
            call("run", str(self.work))

        os.environ["FAKE_LEAK"] = "1"
        try:
            code, out, _ = call("preflight", str(self.work))
        finally:
            del os.environ["FAKE_LEAK"]
        self.assertEqual(code, 1)
        self.assertIn("canary board: expected absent, found present", out)

        code, out, _ = call("preflight", str(self.work))
        self.assertEqual(code, 0, out)
        self.assertEqual(out.count("PASS"), 3)

        marker = self.tmp / "fail-once"
        marker.write_text("x")
        os.environ["FAKE_FAIL_ONCE"] = str(marker)
        code, out, _ = call("run", str(self.work))
        self.assertEqual(code, 1, out)
        self.assertIn("1 run(s) produced no attempt", out)
        runs = json.loads((self.work / "runs.json").read_text())
        self.assertEqual(len(runs), 6)
        statuses = [json.loads((self.work / "runs" / r["id"] / "run.json").read_text())["status"] for r in runs]
        self.assertEqual(sorted(statuses), ["done"] * 5 + ["runner-failed"])
        with self.assertRaises(SystemExit):
            call("blind", str(self.work))
        code, out, _ = call("run", str(self.work))
        self.assertIn("0 of 6 runs pending", out)
        code, out, _ = call("run", str(self.work), "--retry-failed")
        self.assertEqual(code, 0, out)
        self.assertIn("1 of 6 runs pending", out)

        code, out, _ = call("blind", str(self.work))
        self.assertEqual(code, 0, out)
        key = json.loads((self.work / "key.json").read_text())
        blind = Path(json.loads((self.work / "blind.json").read_text())["path"])
        self.assertTrue(blind.is_relative_to(os.path.realpath(self.tmp / "state" / "context-diet-blind")))
        self.assertNotIn(str(self.work), str(blind))
        for path in blind.rglob("*"):
            if path.is_file():
                content = path.read_text()
                self.assertNotIn(str(self.work), content)
                for run in runs:
                    self.assertNotIn(run["id"], content)
        some = blind / sorted(key)[0]
        diff = (some / "diff.patch").read_text()
        self.assertIn("result.txt", diff)
        self.assertNotIn("AGENTS.md", diff)
        self.assertNotIn("\nindex ", diff)
        self.assertTrue((some / "task.md").is_file() and (some / "rubric.md").is_file())
        with self.assertRaises(SystemExit):
            call("blind", str(self.work))

        by_run = {r["id"]: r for r in runs}
        judge = {"A": 8, "B": 8, "C": 5}
        scores = {bid: {"score": judge[by_run[rid]["condition"]], "why": "x"} for bid, rid in key.items()}
        (blind / "scores.json").write_text(json.dumps(scores))
        code, out, _ = call("score", str(self.work))
        self.assertEqual(code, 0, out)
        self.assertIn("Adopted: **B**", out)
        self.assertIn("B vs C: +5 ≥ 2 → adopted", out)
        self.assertIn("A vs B: +0 < 2 → dropped", out)
        self.assertIn("remove `.claude/skills`", out)
        self.assertIn("Isolation preflight: passed", out)
        self.assertIn("| `docs/style.md` | doc |", out)
        self.assertIn("Never opened in any run: `README.md`", out)
        leaks, others = out.split("## Leaks")[1].split("## Other lookups")
        self.assertIn("none", leaks)
        self.assertIn("called skill `helper`, which is not part of this condition", others)
        self.assertIn("tried to open `docs/style.md`, which this condition removed", others)
        self.assertIn("| task1 | strict | C 2 |", out)
        self.assertNotIn("Not valid", out)
        card = json.loads((self.work / "scorecard.json").read_text())
        self.assertEqual(card["adopted"], "B")
        self.assertTrue(card["valid"])

        transcript = self.work / "runs" / runs[0]["id"] / "transcript.jsonl"
        with transcript.open("a") as f:
            f.write(json.dumps({"type": "assistant", "message": {"content": [{
                "type": "tool_use", "name": "Bash",
                "input": {"command": "cat ~/.claude/skills/x/SKILL.md"}}]}}) + "\n")
        code, out, _ = call("score", str(self.work))
        self.assertEqual(code, 1)
        self.assertIn("**Not valid: 1 leak(s).**", out)
        self.assertIn("`~/.claude/skills/x/SKILL.md`", out.split("## Leaks")[1].split("## Other")[0])

        scores[sorted(key)[0]] = {"score": 11}
        (blind / "scores.json").write_text(json.dumps(scores))
        code, out, _ = call("score", str(self.work))
        self.assertEqual(code, 1)

    def test_tasks_name_their_runner_and_preflight_covers_each(self):
        plan = json.loads((self.work / "plan.json").read_text())
        command = plan["runner"]
        plan["runner"] = {"runner-x": command, "runner-y": command + " --strong"}
        plan["tasks"].append(dict(plan["tasks"][0], id="task2", runner="runner-y"))
        (self.work / "plan.json").write_text(json.dumps(plan))
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 2)
        self.assertIn("task task1: runner must name one of runner-x, runner-y", err)
        plan["tasks"][0]["runner"] = "runner-x"
        plan["reps"] = 1
        (self.work / "plan.json").write_text(json.dumps(plan))
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 0, err)
        code, out, _ = call("preflight", str(self.work))
        self.assertEqual(code, 0, out)
        self.assertEqual(out.count("PASS"), 6)
        self.assertIn("PASS C@runner-y", out)
        code, out, _ = call("run", str(self.work))
        self.assertEqual(code, 0, out)
        runs = json.loads((self.work / "runs.json").read_text())
        used = {r["task"]: json.loads((self.work / "runs" / r["id"] / "run.json").read_text())["runner"] for r in runs}
        self.assertEqual(used, {"task1": "runner-x", "task2": "runner-y"})
        code, out, _ = call("blind", str(self.work))
        self.assertEqual(code, 0, out)
        blind = Path(json.loads((self.work / "blind.json").read_text())["path"])
        for path in blind.rglob("*"):
            if path.is_file():
                self.assertNotIn("runner-", path.read_text())

    def test_locked_plan_cannot_change(self):
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 0, err)
        write(self.work / "rubric.md", "A different rubric.\n")
        code, _, err = call("preflight", str(self.work))
        self.assertEqual(code, 2)
        self.assertIn("changed after prepare locked it", err)

    def test_plan_validation_names_the_problem(self):
        plan = json.loads((self.work / "plan.json").read_text())
        plan["runnr"] = plan.pop("runner")
        (self.work / "plan.json").write_text(json.dumps(plan))
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 2)
        self.assertIn("unknown plan keys: runnr", err)

    def test_prepare_refuses_paths_through_symlinks(self):
        outside = self.tmp / "outside-skills"
        shutil.move(str(self.repo / ".claude/skills"), str(outside))
        (self.repo / ".claude/skills").symlink_to(outside)
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "link skills")
        plan = json.loads((self.work / "plan.json").read_text())
        plan["conditions"]["B"] = {"remove": [".claude/skills/helper"]}
        (self.work / "plan.json").write_text(json.dumps(plan))
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 2)
        self.assertIn("goes through the symbolic link .claude/skills", err)
        self.assertTrue((outside / "helper/SKILL.md").is_file())

    def test_canary_answer_must_be_in_its_file(self):
        plan = json.loads((self.work / "plan.json").read_text())
        plan["canaries"][0]["answer"] = "HERON-99"
        (self.work / "plan.json").write_text(json.dumps(plan))
        code, _, err = call("prepare", str(self.work))
        self.assertEqual(code, 2)
        self.assertIn("answer does not appear in AGENTS.md", err)


if __name__ == "__main__":
    unittest.main()
