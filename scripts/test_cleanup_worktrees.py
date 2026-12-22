import json
import os
import pathlib
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))


def run_git(repo: pathlib.Path, *args: str) -> str:
    res = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=True,
    )
    return res.stdout.strip()


def write_derived_data_entry(
    derived_data_dir: pathlib.Path,
    name: str,
    workspace_path: pathlib.Path | str | None,
    payload_bytes: int = 256,
) -> pathlib.Path:
    entry = derived_data_dir / name
    entry.mkdir(parents=True, exist_ok=True)
    if workspace_path is not None:
        with (entry / "info.plist").open("wb") as fh:
            plistlib.dump({"WorkspacePath": str(workspace_path)}, fh)
    (entry / "Build").mkdir(exist_ok=True)
    (entry / "Build" / "artifact.bin").write_bytes(b"x" * payload_bytes)
    return entry


def pull(head: str, base: str = "main", merged: bool = True) -> dict:
    return {
        "merged_at": "2026-12-06T01:17:03Z" if merged else None,
        "base": {"ref": base},
        "head": {"sha": head},
    }


class CleanupWorktreesTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self.tmp_obj.name).resolve()
        self.lsregister_log = self.tmp / "lsregister.log"
        self.fake_lsregister = self.tmp / "fake-lsregister"
        self.fake_lsregister.write_text(
            "#!/usr/bin/env bash\n"
            f'echo "$*" >> {str(self.lsregister_log)!r}\n'
            'if [[ -n "${FAKE_LSREGISTER_FAIL:-}" ]]; then exit 1; fi\n',
            encoding="utf-8",
        )
        self.fake_lsregister.chmod(0o755)
        env_patch = mock.patch.dict(os.environ, {"LSREGISTER": str(self.fake_lsregister)})
        env_patch.start()
        self.addCleanup(env_patch.stop)
        self.remote = self.tmp / "origin.git"
        self.repo = self.tmp / "real-coffee"
        self.worktree_dir = self.tmp / "real-coffee-worktrees"
        self.derived_data_dir = self.tmp / "DerivedData"
        self.worktree_dir.mkdir()
        self.derived_data_dir.mkdir()

        subprocess.run(
            ["git", "init", "--bare", "--initial-branch=main", str(self.remote)],
            check=True,
            capture_output=True,
            text=True,
        )
        subprocess.run(
            ["git", "init", "--initial-branch=main", str(self.repo)],
            check=True,
            capture_output=True,
            text=True,
        )
        run_git(self.repo, "config", "user.email", "test@example.com")
        run_git(self.repo, "config", "user.name", "Test User")
        run_git(self.repo, "remote", "add", "origin", str(self.remote))
        (self.repo / "README.md").write_text("root\n", encoding="utf-8")
        run_git(self.repo, "add", "README.md")
        run_git(self.repo, "commit", "-m", "initial commit")
        run_git(self.repo, "push", "-u", "origin", "main")

    def tearDown(self) -> None:
        self.tmp_obj.cleanup()

    def create_worktree(self, name: str, branch: str) -> pathlib.Path:
        wt_path = self.worktree_dir / name
        run_git(self.repo, "worktree", "add", "-b", branch, str(wt_path), "origin/main")
        run_git(wt_path, "config", "user.email", "test@example.com")
        run_git(wt_path, "config", "user.name", "Test User")
        return wt_path

    def create_agent_worktree(self, agent_id: str, branch: str | None = None) -> pathlib.Path:
        wt_path = self.repo / ".claude" / "worktrees" / f"agent-{agent_id}"
        run_git(
            self.repo,
            "worktree",
            "add",
            "-b",
            f"worktree-agent-{agent_id}",
            str(wt_path),
            "origin/main",
        )
        run_git(wt_path, "config", "user.email", "test@example.com")
        run_git(wt_path, "config", "user.name", "Test User")
        if branch:
            run_git(wt_path, "switch", "-c", branch)
        return wt_path

    def create_detached_agent_worktree(self, agent_id: str) -> tuple[pathlib.Path, str]:
        wt_path = self.repo / ".claude" / "worktrees" / f"agent-{agent_id}"
        run_git(self.repo, "worktree", "add", "--detach", str(wt_path), "origin/main")
        (wt_path / f"{agent_id}.txt").write_text("work\n", encoding="utf-8")
        run_git(wt_path, "add", f"{agent_id}.txt")
        run_git(wt_path, "commit", "-m", f"work {agent_id}")
        return wt_path, run_git(wt_path, "rev-parse", "HEAD")

    def gh_stub_env(self, pulls_by_commit: dict[str, list[dict]]) -> dict[str, str]:
        bin_dir = self.tmp / "gh-bin"
        bin_dir.mkdir(exist_ok=True)
        data = self.tmp / "gh-pulls.json"
        data.write_text(json.dumps(pulls_by_commit), encoding="utf-8")
        stub = bin_dir / "gh"
        stub.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env python3",
                    "import json, sys",
                    f"pulls = json.loads(open({str(data)!r}).read())",
                    "args = sys.argv[1:]",
                    "if args[:1] == ['api']:",
                    "    sha = args[1].split('/commits/')[1].split('/')[0]",
                    "    if sha not in pulls:",
                    "        sys.exit('gh: No commit found for SHA: ' + sha + ' (HTTP 422)')",
                    "    print(json.dumps(pulls[sha]))",
                    "else:",
                    "    print('[]')",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        stub.chmod(stub.stat().st_mode | stat.S_IXUSR)
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        return env

    def merge_agent_work(self, wt_path: pathlib.Path, branch: str) -> None:
        (wt_path / f"{branch}.txt").write_text("work\n", encoding="utf-8")
        run_git(wt_path, "add", f"{branch}.txt")
        run_git(wt_path, "commit", "-m", f"work {branch}")
        run_git(self.repo, "merge", "--ff-only", branch)
        run_git(self.repo, "push", "origin", "main")

    def lock_agent_worktree(self, wt_path: pathlib.Path, reason: str) -> None:
        run_git(self.repo, "worktree", "lock", "--reason", reason, str(wt_path))

    def exited_pid(self) -> int:
        proc = subprocess.Popen([sys.executable, "-c", "pass"])
        proc.wait(timeout=10)
        return proc.pid

    def branch_exists(self, branch: str) -> bool:
        return bool(run_git(self.repo, "branch", "--list", branch))

    def invoke_cli(self, *extra_args: str, gh_pulls: dict[str, list[dict]] | None = None) -> dict:
        script = SCRIPTS_DIR / "cleanup-worktrees.sh"
        res = subprocess.run(
            [
                str(script),
                "--repo",
                str(self.repo),
                "--worktree-dir",
                str(self.worktree_dir),
                "--derived-data-dir",
                str(self.derived_data_dir),
                "--base-ref",
                "origin/main",
                *(() if gh_pulls is not None else ("--offline",)),
                *extra_args,
            ],
            capture_output=True,
            text=True,
            check=True,
            env=self.gh_stub_env(gh_pulls) if gh_pulls is not None else None,
        )
        return json.loads(res.stdout)

    def make_app(self, root: pathlib.Path, *parts: str) -> pathlib.Path:
        app = root.joinpath(*parts)
        (app / "Contents").mkdir(parents=True)
        (app / "Contents" / "Info.plist").write_bytes(b"x")
        return app

    def lsregister_calls(self) -> list[str]:
        if not self.lsregister_log.exists():
            return []
        return self.lsregister_log.read_text(encoding="utf-8").splitlines()

    def test_derived_data_removal_unregisters_every_app_first(self) -> None:
        orphan = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-dead1",
            self.worktree_dir / "88-deleted" / "apple" / "RealCoffee.xcodeproj",
        )
        mac_app = self.make_app(orphan, "Build", "Products", "Debug", "RealCoffee.app")
        ios_app = self.make_app(orphan, "Build", "Products", "Debug-iphonesimulator", "RealCoffee.app")
        live = write_derived_data_entry(
            self.derived_data_dir, "RealCoffee-main1", self.repo / "apple" / "RealCoffee.xcodeproj"
        )
        live_app = self.make_app(live, "Build", "Products", "Debug", "RealCoffee.app")

        self.invoke_cli()

        self.assertFalse(orphan.exists())
        self.assertEqual(
            sorted(self.lsregister_calls()), sorted([f"-u {mac_app}", f"-u {ios_app}"])
        )
        self.assertNotIn(f"-u {live_app}", self.lsregister_calls())

    def test_dry_run_does_not_unregister(self) -> None:
        orphan = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-dead1",
            self.worktree_dir / "88-deleted" / "apple" / "RealCoffee.xcodeproj",
        )
        self.make_app(orphan, "Build", "Products", "Debug", "RealCoffee.app")

        self.invoke_cli("--dry-run")

        self.assertTrue(orphan.exists())
        self.assertEqual(self.lsregister_calls(), [])

    def test_lsregister_failure_does_not_block_removal(self) -> None:
        orphan = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-dead1",
            self.worktree_dir / "88-deleted" / "apple" / "RealCoffee.xcodeproj",
        )
        self.make_app(orphan, "Build", "Products", "Debug", "RealCoffee.app")

        with mock.patch.dict(os.environ, {"FAKE_LSREGISTER_FAIL": "1"}):
            summary = self.invoke_cli()

        self.assertEqual(summary["removedDerivedData"], [str(orphan)])
        self.assertFalse(orphan.exists())
        self.assertEqual(len(self.lsregister_calls()), 1)

    def test_missing_lsregister_does_not_block_removal(self) -> None:
        orphan = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-dead1",
            self.worktree_dir / "88-deleted" / "apple" / "RealCoffee.xcodeproj",
        )
        self.make_app(orphan, "Build", "Products", "Debug", "RealCoffee.app")

        with mock.patch.dict(os.environ, {"LSREGISTER": str(self.tmp / "absent")}):
            summary = self.invoke_cli()

        self.assertEqual(summary["removedDerivedData"], [str(orphan)])
        self.assertFalse(orphan.exists())

    def test_worktree_removal_unregisters_apps_under_its_build_directory(self) -> None:
        (self.repo / ".git" / "info" / "exclude").write_text("build/\n", encoding="utf-8")
        merged = self.create_worktree("50-merged", "50-merged")
        self.merge_agent_work(merged, "50-merged")
        built = self.make_app(merged, "build", "DerivedData", "RealCoffee", "Build", "Products", "Debug", "RealCoffee.app")
        kept = self.create_worktree("51-live", "51-live")
        (kept / "dirty.txt").write_text("wip\n", encoding="utf-8")
        kept_app = self.make_app(kept, "build", "DerivedData", "RealCoffee", "Build", "Products", "Debug", "RealCoffee.app")

        self.invoke_cli()

        self.assertFalse(merged.exists())
        self.assertEqual(self.lsregister_calls(), [f"-u {built}"])
        self.assertTrue(kept_app.exists())

    def check_sandbox(self, lint_exit: int) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path]:
        sandbox = self.tmp / "check-sandbox"
        (sandbox / "scripts").mkdir(parents=True)
        for name in ("check", "cleanup_worktrees.py"):
            shutil.copy2(REPO_ROOT / "scripts" / name, sandbox / "scripts" / name)
        for name in ("lint_no_comments.py", "lint_forbidden.py", "entitlements_network.py"):
            exit_code = lint_exit if name == "lint_no_comments.py" else 0
            (sandbox / "scripts" / name).write_text(
                f"raise SystemExit({exit_code})\n", encoding="utf-8"
            )
        for name in (
            "test_lint_stub.py",
            "test_cleanup_stub.py",
            "test_driver_stub.py",
            "test_deadline.py",
            "test_generator_widths.py",
            "test_verify_release.py",
            "test_bundle_versions.py",
            "test_entitlements_network.py",
            "test_sparkle_sign.py",
            "test_bundle_extension.py",
            "test_publish_appcast.py",
            "test_hosted.py",
        ):
            (sandbox / "scripts" / name).write_text(
                "import unittest\n\n\nclass T(unittest.TestCase):\n    def test_ok(self):\n        pass\n",
                encoding="utf-8",
            )
        app = self.make_app(
            sandbox, "build", "DerivedData", "RealCoffee", "Build", "Products", "Debug", "RealCoffee.app"
        )
        kit_app = self.make_app(
            sandbox, "build", "DerivedData", "RealCoffeeKit", "Build", "Products", "Debug-iphonesimulator", "Runner.app"
        )
        return sandbox, app, kit_app

    def test_check_unregisters_built_apps_on_success(self) -> None:
        sandbox, app, kit_app = self.check_sandbox(lint_exit=0)

        res = subprocess.run(
            [str(sandbox / "scripts" / "check")], capture_output=True, text=True, check=False
        )

        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(
            sorted(self.lsregister_calls()),
            sorted([f"-u {os.path.realpath(app)}", f"-u {os.path.realpath(kit_app)}"]),
        )

    def test_check_unregisters_built_apps_on_failure(self) -> None:
        sandbox, app, kit_app = self.check_sandbox(lint_exit=1)

        res = subprocess.run(
            [str(sandbox / "scripts" / "check")], capture_output=True, text=True, check=False
        )

        self.assertEqual(res.returncode, 1)
        self.assertEqual(
            sorted(self.lsregister_calls()),
            sorted([f"-u {os.path.realpath(app)}", f"-u {os.path.realpath(kit_app)}"]),
        )

    def apple_check_sandbox(
        self,
        xcodebuild_sleep_scheme: str | None = None,
        xcodebuild_sleep_seconds: float = 30,
    ) -> tuple[subprocess.CompletedProcess[str], pathlib.Path]:
        sandbox, _app, _kit_app = self.check_sandbox(lint_exit=0)
        bin_dir = self.tmp / "apple-check-bin"
        bin_dir.mkdir()

        uname_stub = bin_dir / "uname"
        uname_stub.write_text("#!/usr/bin/env bash\necho Darwin\n", encoding="utf-8")
        uname_stub.chmod(uname_stub.stat().st_mode | stat.S_IXUSR)

        swift_stub = bin_dir / "swift"
        swift_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        swift_stub.chmod(swift_stub.stat().st_mode | stat.S_IXUSR)

        xcodegen_stub = bin_dir / "xcodegen"
        xcodegen_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        xcodegen_stub.chmod(xcodegen_stub.stat().st_mode | stat.S_IXUSR)

        xcodebuild_log = self.tmp / "xcodebuild-invocations.log"
        xcodebuild_stub = bin_dir / "xcodebuild"
        xcodebuild_stub.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    'printf \'%s\\n\' "$@" >> "${XCODEBUILD_LOG}"',
                    "printf -- '---\\n' >> \"${XCODEBUILD_LOG}\"",
                    'scheme=""',
                    'prev=""',
                    'for arg in "$@"; do',
                    '    if [[ "${prev}" == "-scheme" ]]; then',
                    '        scheme="${arg}"',
                    "    fi",
                    '    prev="${arg}"',
                    "done",
                    'if [[ -n "${XCODEBUILD_SLEEP_SCHEME:-}" && "${scheme}" == "${XCODEBUILD_SLEEP_SCHEME}" ]]; then',
                    '    sleep "${XCODEBUILD_SLEEP_SECONDS:-30}"',
                    "fi",
                    "exit 0",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        xcodebuild_stub.chmod(xcodebuild_stub.stat().st_mode | stat.S_IXUSR)

        build_apple_rust_stub = sandbox / "scripts" / "build-apple-rust.sh"
        build_apple_rust_stub.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
        build_apple_rust_stub.chmod(build_apple_rust_stub.stat().st_mode | stat.S_IXUSR)

        shutil.copy2(REPO_ROOT / "scripts" / "deadline", sandbox / "scripts" / "deadline")
        (sandbox / "scripts" / "deadline").chmod((sandbox / "scripts" / "deadline").stat().st_mode | stat.S_IXUSR)

        (sandbox / "apple" / "Packages" / "RealCoffeeKit").mkdir(parents=True)
        (sandbox / "apple" / "Packages" / "RealCoffeeKit" / "Package.swift").write_text("", encoding="utf-8")
        (sandbox / "apple" / "project.yml").write_text("", encoding="utf-8")

        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env['PATH']}"
        env["SIMQ_DEVICE"] = "00000000-0000-0000-0000-000000000000"
        env["XCODEBUILD_LOG"] = str(xcodebuild_log)
        if xcodebuild_sleep_scheme is not None:
            env["XCODEBUILD_SLEEP_SCHEME"] = xcodebuild_sleep_scheme
            env["XCODEBUILD_SLEEP_SECONDS"] = str(xcodebuild_sleep_seconds)

        res = subprocess.run(
            [str(sandbox / "scripts" / "check")],
            capture_output=True,
            text=True,
            check=False,
            env=env,
        )
        return res, xcodebuild_log

    def assert_apple_test_allowances(self, expected_defaults: dict[str, str], maximum: str) -> None:
        res, xcodebuild_log = self.apple_check_sandbox()

        self.assertEqual(res.returncode, 0, res.stderr)
        invocations = xcodebuild_log.read_text(encoding="utf-8").split("---\n")
        invocations = [inv for inv in invocations if inv.strip()]
        self.assertEqual(len(invocations), 3, res.stderr)
        defaults = {}
        for invocation in invocations:
            args = invocation.splitlines()
            self.assertEqual(args[0], "test")
            scheme = args[args.index("-scheme") + 1]
            self.assertEqual(args.count("-test-timeouts-enabled"), 1)
            self.assertEqual(args[args.index("-test-timeouts-enabled") + 1], "YES")
            self.assertEqual(args.count("-default-test-execution-time-allowance"), 1)
            defaults[scheme] = args[args.index("-default-test-execution-time-allowance") + 1]
            self.assertEqual(args.count("-maximum-test-execution-time-allowance"), 1)
            self.assertEqual(args[args.index("-maximum-test-execution-time-allowance") + 1], maximum)
        self.assertEqual(defaults, expected_defaults)

    def test_check_apple_xcodebuild_test_invocations_carry_timeout_flags(self) -> None:
        with mock.patch.dict(os.environ):
            os.environ.pop("RC_TEST_DEFAULT_EXECUTION_TIME_ALLOWANCE_SECONDS", None)
            os.environ.pop("RC_TEST_MAXIMUM_EXECUTION_TIME_ALLOWANCE_SECONDS", None)
            self.assert_apple_test_allowances(
                {"RealCoffee": "60", "RealCoffeeKit": "60", "RealCoffeeiOS": "120"}, "180"
            )

    def test_check_apple_xcodebuild_test_invocations_honor_timeout_overrides(self) -> None:
        overrides = {
            "RC_TEST_DEFAULT_EXECUTION_TIME_ALLOWANCE_SECONDS": "90",
            "RC_TEST_MAXIMUM_EXECUTION_TIME_ALLOWANCE_SECONDS": "150",
        }
        with mock.patch.dict(os.environ, overrides):
            self.assert_apple_test_allowances(
                {"RealCoffee": "90", "RealCoffeeKit": "90", "RealCoffeeiOS": "90"}, "150"
            )

    def test_check_macos_scheme_xcodebuild_test_is_bounded_by_its_deadline(self) -> None:
        with mock.patch.dict(os.environ, {"RC_MACOS_SCHEME_TEST_DEADLINE_SECONDS": "1"}):
            res, _xcodebuild_log = self.apple_check_sandbox(xcodebuild_sleep_scheme="RealCoffee")

        self.assertEqual(res.returncode, 124, res.stderr)

    def test_check_kit_scheme_xcodebuild_test_is_bounded_by_its_deadline(self) -> None:
        with mock.patch.dict(os.environ, {"RC_KIT_SCHEME_TEST_DEADLINE_SECONDS": "1"}):
            res, _xcodebuild_log = self.apple_check_sandbox(xcodebuild_sleep_scheme="RealCoffeeKit")

        self.assertEqual(res.returncode, 124, res.stderr)

    def test_check_ios_scheme_xcodebuild_test_is_bounded_by_its_deadline(self) -> None:
        with mock.patch.dict(os.environ, {"RC_IOS_SCHEME_TEST_DEADLINE_SECONDS": "1"}):
            res, _xcodebuild_log = self.apple_check_sandbox(xcodebuild_sleep_scheme="RealCoffeeiOS")

        self.assertEqual(res.returncode, 124, res.stderr)

    def test_detached_worktree_at_squash_merged_pr_head_is_removed(self) -> None:
        wt, head = self.create_detached_agent_worktree("ddd111")
        run_git(self.repo, "merge", "--squash", head)
        run_git(self.repo, "commit", "-m", "squash ddd111")
        run_git(self.repo, "push", "origin", "main")

        summary = self.invoke_cli(gh_pulls={head: [pull(head)]})

        self.assertEqual(summary["skippedWorktrees"], [])
        self.assertEqual(summary["removedWorktrees"], [str(wt)])
        self.assertFalse(wt.exists())

    def test_detached_worktree_without_pr_merged_into_base_is_kept(self) -> None:
        open_wt, open_head = self.create_detached_agent_worktree("ddd222")
        side_wt, side_head = self.create_detached_agent_worktree("ddd333")
        unknown_wt, _ = self.create_detached_agent_worktree("ddd444")

        summary = self.invoke_cli(
            gh_pulls={
                open_head: [pull(open_head, merged=False)],
                side_head: [pull(side_head, base="feature")],
            }
        )

        self.assertEqual(summary["removedWorktrees"], [])
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        for wt in (open_wt, side_wt, unknown_wt):
            self.assertEqual(skipped_by_path[str(wt)], "unmerged commits")
            self.assertTrue(wt.exists())

    def test_dry_run_reports_without_deleting(self) -> None:
        merged_wt = self.create_worktree("10-merged", "10-merged")
        (merged_wt / "merged.txt").write_text("done\n", encoding="utf-8")
        run_git(merged_wt, "add", "merged.txt")
        run_git(merged_wt, "commit", "-m", "merged feature")
        run_git(self.repo, "merge", "--ff-only", "10-merged")
        run_git(self.repo, "push", "origin", "main")

        orphan_app = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-orphan123",
            self.worktree_dir / "99-gone" / "apple" / "RealCoffee.xcodeproj",
        )
        orphan_kit = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffeeKit-orphan456",
            self.worktree_dir / "99-gone" / "apple" / "Packages" / "RealCoffeeKit",
        )

        summary = self.invoke_cli("--dry-run")

        self.assertTrue(summary["dryRun"])
        self.assertEqual(summary["removedWorktrees"], [str(merged_wt)])
        self.assertEqual(summary["removedBranches"], ["10-merged"])
        self.assertEqual(
            sorted(summary["removedDerivedData"]),
            sorted([str(orphan_app), str(orphan_kit)]),
        )
        self.assertGreater(summary["reclaimedBytes"], 0)
        self.assertTrue(merged_wt.exists())
        self.assertTrue(orphan_app.exists())
        self.assertTrue(orphan_kit.exists())
        branches = run_git(self.repo, "branch", "--list", "10-merged")
        self.assertIn("10-merged", branches)

    def test_real_run_removes_merged_and_preserves_unmerged_dirty_and_main(self) -> None:
        merged_wt = self.create_worktree("11-merged", "11-merged")
        (merged_wt / "m.txt").write_text("m\n", encoding="utf-8")
        run_git(merged_wt, "add", "m.txt")
        run_git(merged_wt, "commit", "-m", "merged")
        run_git(self.repo, "merge", "--ff-only", "11-merged")
        run_git(self.repo, "push", "origin", "main")

        unmerged_wt = self.create_worktree("12-unmerged", "12-unmerged")
        (unmerged_wt / "u.txt").write_text("u\n", encoding="utf-8")
        run_git(unmerged_wt, "add", "u.txt")
        run_git(unmerged_wt, "commit", "-m", "ahead commit")

        dirty_wt = self.create_worktree("13-dirty", "13-dirty")
        (dirty_wt / "dirty.txt").write_text("uncommitted\n", encoding="utf-8")

        summary = self.invoke_cli()

        self.assertFalse(summary["dryRun"])
        self.assertEqual(summary["removedWorktrees"], [str(merged_wt)])
        self.assertEqual(summary["removedBranches"], ["11-merged"])
        self.assertFalse(merged_wt.exists())
        self.assertEqual(run_git(self.repo, "branch", "--list", "11-merged"), "")

        self.assertTrue(unmerged_wt.exists())
        self.assertTrue(dirty_wt.exists())
        self.assertTrue(self.repo.exists())
        self.assertIn("12-unmerged", run_git(self.repo, "branch", "--list", "12-unmerged"))
        self.assertIn("13-dirty", run_git(self.repo, "branch", "--list", "13-dirty"))
        self.assertIn("main", run_git(self.repo, "branch", "--list", "main"))

        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertIn(str(unmerged_wt), skipped_by_path)
        self.assertIn(str(dirty_wt), skipped_by_path)

    def test_agent_worktree_derived_data_follows_worktree_removal(self) -> None:
        merged = self.create_agent_worktree("jjj111", "40-merged")
        self.merge_agent_work(merged, "40-merged")
        live = self.create_agent_worktree("jjj222", "41-live")
        (live / "dirty.txt").write_text("wip\n", encoding="utf-8")
        gone = self.repo / ".claude" / "worktrees" / "agent-jjj333"

        removed_dd = write_derived_data_entry(
            self.derived_data_dir, "RealCoffee-agentmerged", merged / "apple" / "RealCoffee.xcodeproj"
        )
        gone_dd = write_derived_data_entry(
            self.derived_data_dir, "RealCoffeeKit-agentgone", gone / "apple" / "Packages" / "RealCoffeeKit"
        )
        live_dd = write_derived_data_entry(
            self.derived_data_dir, "RealCoffee-agentlive", live / "apple" / "RealCoffee.xcodeproj"
        )
        main_dd = write_derived_data_entry(
            self.derived_data_dir, "RealCoffee-mainco", self.repo / "apple" / "RealCoffee.xcodeproj"
        )

        summary = self.invoke_cli()

        self.assertEqual(
            sorted(summary["removedDerivedData"]), sorted([str(removed_dd), str(gone_dd)])
        )
        self.assertFalse(removed_dd.exists())
        self.assertFalse(gone_dd.exists())
        self.assertTrue(live_dd.exists())
        self.assertTrue(main_dd.exists())

    def test_derived_data_cleanup_scope_and_preservations(self) -> None:
        existing_wt = self.create_worktree("14-active", "14-active")
        (existing_wt / "a.txt").write_text("a\n", encoding="utf-8")
        run_git(existing_wt, "add", "a.txt")
        run_git(existing_wt, "commit", "-m", "active")

        orphan_app = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-dead1",
            self.worktree_dir / "88-deleted" / "apple" / "RealCoffee.xcodeproj",
            payload_bytes=512,
        )
        orphan_kit = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffeeKit-dead2",
            self.worktree_dir / "88-deleted" / "apple" / "Packages" / "RealCoffeeKit",
            payload_bytes=512,
        )
        main_dd = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-main1",
            self.repo / "apple" / "RealCoffee.xcodeproj",
        )
        existing_wt_dd = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-wt1",
            existing_wt / "apple" / "RealCoffee.xcodeproj",
        )
        other_app_dd = write_derived_data_entry(
            self.derived_data_dir,
            "OtherApp-dead3",
            self.worktree_dir / "88-deleted" / "OtherApp.xcodeproj",
        )
        no_plist_dd = write_derived_data_entry(
            self.derived_data_dir,
            "RealCoffee-noplist",
            None,
        )

        summary = self.invoke_cli()

        self.assertEqual(
            sorted(summary["removedDerivedData"]),
            sorted([str(orphan_app), str(orphan_kit)]),
        )
        self.assertGreaterEqual(summary["reclaimedBytes"], 1024)
        self.assertFalse(orphan_app.exists())
        self.assertFalse(orphan_kit.exists())
        self.assertTrue(main_dd.exists())
        self.assertTrue(existing_wt_dd.exists())
        self.assertTrue(other_app_dd.exists())
        self.assertTrue(no_plist_dd.exists())

    def test_active_process_skips_merged_worktree(self) -> None:
        merged_wt = self.create_worktree("15-busy", "15-busy")
        (merged_wt / "b.txt").write_text("b\n", encoding="utf-8")
        run_git(merged_wt, "add", "b.txt")
        run_git(merged_wt, "commit", "-m", "busy")
        run_git(self.repo, "merge", "--ff-only", "15-busy")
        run_git(self.repo, "push", "origin", "main")

        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            cwd=str(merged_wt),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            summary = self.invoke_cli()
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        self.assertTrue(merged_wt.exists())
        self.assertEqual(summary["removedWorktrees"], [])
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertIn(str(merged_wt), skipped_by_path)

    def test_process_listing_failure_fails_safe(self) -> None:
        import cleanup_worktrees

        merged_wt = self.create_worktree("16-failsafe", "16-failsafe")
        (merged_wt / "f.txt").write_text("f\n", encoding="utf-8")
        run_git(merged_wt, "add", "f.txt")
        run_git(merged_wt, "commit", "-m", "failsafe")
        run_git(self.repo, "merge", "--ff-only", "16-failsafe")
        run_git(self.repo, "push", "origin", "main")

        with mock.patch.object(cleanup_worktrees, "list_active_cwds", return_value=(False, [])):
            summary = cleanup_worktrees.cleanup(
                repo=self.repo,
                worktree_dir=self.worktree_dir,
                derived_data_dir=self.derived_data_dir,
                base_ref="origin/main",
                dry_run=False,
                offline=True,
            )

        self.assertTrue(merged_wt.exists())
        self.assertEqual(summary["removedWorktrees"], [])
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertIn(str(merged_wt), skipped_by_path)

    def test_untracked_stale_dirs_and_unpushed_repo_protection(self) -> None:
        stale_remnant = self.worktree_dir / "17-partial-remnant"
        stale_remnant.mkdir()
        (stale_remnant / "leftover.txt").write_text("partial\n", encoding="utf-8")

        unpushed_repo = self.worktree_dir / "18-manual-repo"
        unpushed_repo.mkdir()
        run_git(unpushed_repo, "init", "-b", "main")
        run_git(unpushed_repo, "config", "user.email", "test@example.com")
        run_git(unpushed_repo, "config", "user.name", "Test User")
        (unpushed_repo / "work.txt").write_text("keep\n", encoding="utf-8")
        run_git(unpushed_repo, "add", "work.txt")
        run_git(unpushed_repo, "commit", "-m", "local work")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [str(stale_remnant)])
        self.assertFalse(stale_remnant.exists())
        self.assertTrue(unpushed_repo.exists())
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertIn(str(unpushed_repo), skipped_by_path)

    def test_untracked_dir_containing_registered_worktree_is_kept(self) -> None:
        group = self.worktree_dir / "group"
        group.mkdir()
        nested = group / "feature"
        run_git(self.repo, "worktree", "add", "-b", "feature", str(nested), "origin/main")
        (nested / "wip.txt").write_text("wip\n", encoding="utf-8")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue(nested.exists())
        self.assertTrue((nested / "wip.txt").exists())
        self.assertIn("feature", run_git(self.repo, "branch", "--list", "feature"))
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped_by_path[str(group)], "registered worktree")

    def test_dry_run_does_not_list_removed_worktree_as_skipped(self) -> None:
        merged_wt = self.create_worktree("22-merged", "22-merged")
        (merged_wt / "m.txt").write_text("m\n", encoding="utf-8")
        run_git(merged_wt, "add", "m.txt")
        run_git(merged_wt, "commit", "-m", "merged")
        run_git(self.repo, "merge", "--ff-only", "22-merged")
        run_git(self.repo, "push", "origin", "main")

        summary = self.invoke_cli("--dry-run")

        self.assertEqual(summary["removedWorktrees"], [str(merged_wt)])
        skipped_paths = [item["path"] for item in summary["skippedWorktrees"]]
        self.assertNotIn(str(merged_wt), skipped_paths)

    def test_worktree_with_missing_metadata_is_skipped(self) -> None:
        orphan = self.create_worktree("21-orphan", "21-orphan")
        (orphan / "work.txt").write_text("keep\n", encoding="utf-8")
        shutil.rmtree(self.repo / ".git" / "worktrees" / "21-orphan")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue((orphan / "work.txt").exists())
        skipped_by_path = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped_by_path[str(orphan)], "missing git metadata")

    def test_squash_merged_pr_detected_online(self) -> None:
        import cleanup_worktrees

        squash_wt = self.create_worktree("19-squash", "19-squash")
        (squash_wt / "s.txt").write_text("s\n", encoding="utf-8")
        run_git(squash_wt, "add", "s.txt")
        run_git(squash_wt, "commit", "-m", "squash candidate")
        squash_head = run_git(squash_wt, "rev-parse", "HEAD")

        ahead_wt = self.create_worktree("20-reused", "20-reused")
        (ahead_wt / "r1.txt").write_text("r1\n", encoding="utf-8")
        run_git(ahead_wt, "add", "r1.txt")
        run_git(ahead_wt, "commit", "-m", "first")
        old_head = run_git(ahead_wt, "rev-parse", "HEAD")
        (ahead_wt / "r2.txt").write_text("r2\n", encoding="utf-8")
        run_git(ahead_wt, "add", "r2.txt")
        run_git(ahead_wt, "commit", "-m", "new unmerged commit")

        def fake_gh(repo: pathlib.Path, branch: str) -> list[str]:
            if branch == "19-squash":
                return [squash_head]
            if branch == "20-reused":
                return [old_head]
            return []

        with mock.patch.object(cleanup_worktrees, "query_merged_pr_heads", side_effect=fake_gh):
            summary = cleanup_worktrees.cleanup(
                repo=self.repo,
                worktree_dir=self.worktree_dir,
                derived_data_dir=self.derived_data_dir,
                base_ref="origin/main",
                dry_run=False,
                offline=False,
            )

        self.assertEqual(summary["removedWorktrees"], [str(squash_wt)])
        self.assertEqual(summary["removedBranches"], ["19-squash"])
        self.assertFalse(squash_wt.exists())
        self.assertTrue(ahead_wt.exists())

    def test_merged_agent_worktree_is_removed_with_isolation_branch(self) -> None:
        wt = self.create_agent_worktree("aaa111", "30-merged")
        self.merge_agent_work(wt, "30-merged")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [str(wt)])
        self.assertEqual(
            sorted(summary["removedBranches"]), ["30-merged", "worktree-agent-aaa111"]
        )
        self.assertFalse(wt.exists())
        self.assertFalse(self.branch_exists("30-merged"))
        self.assertFalse(self.branch_exists("worktree-agent-aaa111"))

    def test_agent_worktree_with_uncommitted_changes_is_skipped(self) -> None:
        wt = self.create_agent_worktree("bbb222", "31-dirty")
        self.merge_agent_work(wt, "31-dirty")
        (wt / "dirty.txt").write_text("wip\n", encoding="utf-8")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue(wt.exists())
        skipped = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped[str(wt)], "uncommitted changes")

    def test_agent_worktree_with_active_process_is_skipped(self) -> None:
        wt = self.create_agent_worktree("ccc333", "32-busy")
        self.merge_agent_work(wt, "32-busy")

        proc = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            cwd=str(wt),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            summary = self.invoke_cli()
        finally:
            proc.terminate()
            proc.wait(timeout=5)

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue(wt.exists())
        skipped = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped[str(wt)], "active process")

    def test_agent_worktree_locked_by_exited_pid_is_removed(self) -> None:
        wt = self.create_agent_worktree("ddd444", "33-dead")
        self.merge_agent_work(wt, "33-dead")
        pid = self.exited_pid()
        self.lock_agent_worktree(
            wt, f"claude agent agent-ddd444 (pid {pid} start Sat Dec  5 21:44:28 2026)"
        )

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [str(wt)])
        self.assertFalse(wt.exists())
        self.assertFalse(self.branch_exists("worktree-agent-ddd444"))

    def test_agent_worktree_locked_by_live_pid_is_skipped(self) -> None:
        wt = self.create_agent_worktree("eee555", "34-alive")
        self.merge_agent_work(wt, "34-alive")
        self.lock_agent_worktree(
            wt, f"claude agent agent-eee555 (pid {os.getpid()} start Sat Dec  5 21:44:28 2026)"
        )

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue(wt.exists())
        skipped = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped[str(wt)], "locked worktree")

    def test_agent_worktree_locked_without_pid_is_skipped(self) -> None:
        wt = self.create_agent_worktree("fff666", "35-nopid")
        self.merge_agent_work(wt, "35-nopid")
        self.lock_agent_worktree(wt, "held by hand")
        bare_wt = self.create_agent_worktree("fff777", "36-bare")
        self.merge_agent_work(bare_wt, "36-bare")
        run_git(self.repo, "worktree", "lock", str(bare_wt))

        summary = self.invoke_cli()

        self.assertEqual(summary["removedWorktrees"], [])
        self.assertTrue(wt.exists())
        self.assertTrue(bare_wt.exists())
        skipped = {item["path"]: item["reason"] for item in summary["skippedWorktrees"]}
        self.assertEqual(skipped[str(wt)], "locked worktree")
        self.assertEqual(skipped[str(bare_wt)], "locked worktree")

    def test_orphan_isolation_branch_at_ancestor_is_deleted(self) -> None:
        run_git(self.repo, "branch", "worktree-agent-orphan1", "origin/main")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedBranches"], ["worktree-agent-orphan1"])
        self.assertFalse(self.branch_exists("worktree-agent-orphan1"))

    def test_orphan_isolation_branch_with_unique_commits_is_kept(self) -> None:
        run_git(self.repo, "switch", "-c", "worktree-agent-orphan2")
        (self.repo / "unique.txt").write_text("unique\n", encoding="utf-8")
        run_git(self.repo, "add", "unique.txt")
        run_git(self.repo, "commit", "-m", "unique work")
        run_git(self.repo, "switch", "main")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedBranches"], [])
        self.assertTrue(self.branch_exists("worktree-agent-orphan2"))

    def test_isolation_branch_checked_out_by_skipped_worktree_is_kept(self) -> None:
        wt = self.create_agent_worktree("ggg888")
        (wt / "dirty.txt").write_text("wip\n", encoding="utf-8")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedBranches"], [])
        self.assertTrue(wt.exists())
        self.assertTrue(self.branch_exists("worktree-agent-ggg888"))

    def test_isolation_branch_of_registered_agent_worktree_is_kept_after_switch(self) -> None:
        wt = self.create_agent_worktree("iii000", "38-switched")
        (wt / "dirty.txt").write_text("wip\n", encoding="utf-8")

        summary = self.invoke_cli()

        self.assertEqual(summary["removedBranches"], [])
        self.assertTrue(self.branch_exists("worktree-agent-iii000"))

    def test_dry_run_reports_agent_cleanup_without_deleting(self) -> None:
        wt = self.create_agent_worktree("hhh999", "37-dry")
        self.merge_agent_work(wt, "37-dry")
        run_git(self.repo, "branch", "worktree-agent-orphan3", "origin/main")

        summary = self.invoke_cli("--dry-run")

        self.assertEqual(summary["removedWorktrees"], [str(wt)])
        self.assertEqual(
            sorted(summary["removedBranches"]),
            ["37-dry", "worktree-agent-hhh999", "worktree-agent-orphan3"],
        )
        self.assertTrue(wt.exists())
        self.assertTrue(self.branch_exists("worktree-agent-orphan3"))
        self.assertTrue(self.branch_exists("worktree-agent-hhh999"))

    def test_build_scripts_honor_cargo_target_dir(self) -> None:
        wasm_script = (REPO_ROOT / "scripts" / "build-extension-wasm.sh").read_text(encoding="utf-8")
        apple_script = (REPO_ROOT / "scripts" / "build-apple-rust.sh").read_text(encoding="utf-8")

        self.assertIn("${CARGO_TARGET_DIR:-target}", wasm_script)
        self.assertIn("${CARGO_TARGET_DIR:-target}", apple_script)
        self.assertNotRegex(wasm_script, r'(?:^|[\s"=])target/')
        self.assertNotRegex(apple_script, r'(?:^|[\s"=])target/')

        sandbox = self.tmp / "build-sandbox"
        (sandbox / "scripts").mkdir(parents=True)
        (sandbox / "bin").mkdir()
        shutil.copy2(REPO_ROOT / "scripts" / "build-extension-wasm.sh", sandbox / "scripts" / "build-extension-wasm.sh")
        shutil.copy2(REPO_ROOT / "scripts" / "build-apple-rust.sh", sandbox / "scripts" / "build-apple-rust.sh")

        cargo_stub = sandbox / "bin" / "cargo"
        cargo_stub.write_text(
            "\n".join(
                [
                    "#!/usr/bin/env bash",
                    "set -euo pipefail",
                    'target_dir="${CARGO_TARGET_DIR:-target}"',
                    'if [[ "${1:-}" == "build" ]]; then',
                    '    rust_target=""',
                    '    profile="debug"',
                    '    artifact="librc_ffi.a"',
                    '    while [[ $# -gt 0 ]]; do',
                    '        case "$1" in',
                    '            --target) rust_target="$2"; shift 2 ;;',
                    '            --release) profile="release"; shift ;;',
                    '            rc-wasm) artifact="rc_wasm.wasm"; shift ;;',
                    '            *) shift ;;',
                    "        esac",
                    "    done",
                    '    out="${target_dir}/${rust_target}/${profile}"',
                    '    mkdir -p "${out}"',
                    '    printf "stub-%s" "${artifact}" > "${out}/${artifact}"',
                    'elif [[ "${1:-}" == "run" ]]; then',
                    '    out_dir=""',
                    '    while [[ $# -gt 0 ]]; do',
                    '        case "$1" in',
                    '            --out-dir) out_dir="$2"; shift 2 ;;',
                    '            *) shift ;;',
                    "        esac",
                    "    done",
                    '    mkdir -p "${out_dir}"',
                    '    touch "${out_dir}/rc_ffi.swift" "${out_dir}/RealCoffeeFFI.h" "${out_dir}/RealCoffeeFFI.modulemap"',
                    "fi",
                    "",
                ]
            ),
            encoding="utf-8",
        )
        cargo_stub.chmod(cargo_stub.stat().st_mode | stat.S_IXUSR)

        uname_stub = sandbox / "bin" / "uname"
        uname_stub.write_text("#!/usr/bin/env bash\necho Darwin\n", encoding="utf-8")
        uname_stub.chmod(uname_stub.stat().st_mode | stat.S_IXUSR)

        lipo_stub = sandbox / "bin" / "lipo"
        lipo_stub.write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\nout=""\nin_file=""\nwhile [[ $# -gt 0 ]]; do if [[ "$1" == "-output" ]]; then out="$2"; shift 2; elif [[ "$1" == "-create" ]]; then shift; else if [[ -z "${in_file}" ]]; then in_file="$1"; fi; shift; fi; done\ncp "${in_file}" "${out}"\n',
            encoding="utf-8",
        )
        lipo_stub.chmod(lipo_stub.stat().st_mode | stat.S_IXUSR)

        xcodebuild_stub = sandbox / "bin" / "xcodebuild"
        xcodebuild_stub.write_text(
            '#!/usr/bin/env bash\nset -euo pipefail\nout=""\nwhile [[ $# -gt 0 ]]; do if [[ "$1" == "-output" ]]; then out="$2"; shift 2; else shift; fi; done\nmkdir -p "${out}"\n',
            encoding="utf-8",
        )
        xcodebuild_stub.chmod(xcodebuild_stub.stat().st_mode | stat.S_IXUSR)

        custom_target = self.tmp / "custom-cargo-target"
        env = os.environ.copy()
        env["PATH"] = f"{sandbox / 'bin'}:{env['PATH']}"
        env["CARGO_TARGET_DIR"] = str(custom_target)

        subprocess.run(
            [str(sandbox / "scripts" / "build-extension-wasm.sh")],
            cwd=str(sandbox),
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            (sandbox / "extension" / "wasm" / "rc_wasm.wasm").read_text(encoding="utf-8"),
            "stub-rc_wasm.wasm",
        )
        self.assertFalse((sandbox / "target").exists())

        subprocess.run(
            [str(sandbox / "scripts" / "build-apple-rust.sh"), "--all"],
            cwd=str(sandbox),
            env=env,
            check=True,
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            (sandbox / "apple" / ".rust-artifacts" / "macos" / "librc_ffi.a").read_text(encoding="utf-8"),
            "stub-librc_ffi.a",
        )
        self.assertEqual(
            (sandbox / "apple" / ".rust-artifacts" / "ios-device" / "librc_ffi.a").read_text(encoding="utf-8"),
            "stub-librc_ffi.a",
        )
        self.assertTrue((sandbox / "apple" / ".rust-artifacts" / "RealCoffeeFFI.xcframework").is_dir())
        self.assertFalse((sandbox / "target").exists())


if __name__ == "__main__":
    unittest.main()
