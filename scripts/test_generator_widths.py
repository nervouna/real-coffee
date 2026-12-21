import io
import json
import os
import subprocess
import tempfile
import unittest
from contextlib import ExitStack, contextmanager, redirect_stderr, redirect_stdout
from pathlib import Path
from threading import Event, current_thread
from types import MappingProxyType, SimpleNamespace
from unittest.mock import MagicMock, call, patch

import generator_widths as widths


PRIMARY = "11111111-1111-1111-1111-111111111111"
SECONDARY = "22222222-2222-2222-2222-222222222222"
SYSTEM_APP = b"Status=4, isTerminal=NO, Elapsed=01:13.\n"


class StartupSignal(Event):
    def wait(self, timeout):
        return super().wait(5)


class SimulatorStartupTests(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.calls = []
        self.sleeps = []
        self.elapsed = {}
        self.responses = {"getenv": PRIMARY.encode() + b"\n", "bootstatus": b"private output"}
        self.log = io.StringIO()
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.xcode = self.root / "Selected Xcode.app"
        self.tool = self.xcode / "Contents/Developer/usr/bin/simctl"
        self.tool.parent.mkdir(parents=True)
        self.tool.touch(mode=0o755)
        self.runner = {
            "IOS_XCODE_APP": str(self.xcode),
            "DEVELOPER_DIR": "/private output/other",
            "PATH": "/private output/bin",
            "SIMULATOR_UDID": SECONDARY,
            "SIMULATOR_RUNTIME_VERSION": "private output",
            "SIMCTL_CHILD_SIMULATOR_UDID": SECONDARY,
            "DYLD_INSERT_LIBRARIES": "private output",
            "GITHUB_TOKEN": "private output",
            "LC_UNRELATED": "private output",
            "JOB_VARIABLE": "private output",
        }
        self.parent = MappingProxyType(self.runner)
        host = SimpleNamespace(environ=self.parent, access=os.access, X_OK=os.X_OK)
        stack.enter_context(patch.object(widths, "os", host))
        self.expected_env = {
            "DEVELOPER_DIR": str(self.xcode / "Contents/Developer"),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        }
        self.lookup = stack.enter_context(patch.object(widths.subprocess, "check_output"))
        self.lookup.return_value = os.fsencode(self.tool) + b"\n"
        stack.enter_context(redirect_stdout(self.log))
        stack.enter_context(patch.object(widths.time, "monotonic", lambda: self.now))
        stack.enter_context(patch.object(widths.time, "sleep", self.sleep))
        stack.enter_context(patch.object(widths.subprocess, "run", self.simulate))
        self.exit_status = 0
        self.identity = MagicMock()
        self.identity.poll.side_effect = lambda: self.identity.returncode
        self.identity.communicate.side_effect = self.communicate_identity
        self.identity.wait.side_effect = self.reap_identity
        self.launch_identity = MagicMock(side_effect=self.create_identity)
        self.launch_secondary_identity = MagicMock(side_effect=self.create_identity)
        self.show = MagicMock()
        stack.enter_context(patch.object(widths.subprocess, "Popen", self.start_process))
        stack.enter_context(patch.object(widths, "select", self.readable))
        stack.enter_context(patch.object(widths, "Event", self.new_signal))

    def new_signal(self):
        self.signal = StartupSignal()
        return self.signal

    def create_identity(self, command):
        self.identity_command = command
        self.identity.returncode = None
        self.now += self.elapsed.get("launch", 0)
        return self.identity

    def communicate_identity(self, *, timeout):
        self.assertGreater(timeout, 0)
        command = self.identity_command
        args = command[2:] if command[0] == "xcrun" else command[1:]
        try:
            result = self.complete(command, args, timeout)
        except subprocess.CalledProcessError as error:
            self.identity.returncode = error.returncode
            return error.output, None
        self.identity.returncode = result.returncode
        return result.stdout, None

    def reap_identity(self):
        self.now += self.elapsed.get("cleanup", 0)
        if self.identity.returncode is None and self.identity.kill.called:
            self.identity.returncode = -9
        return self.identity.returncode

    def start_process(self, command, *, stdout, stderr, stdin=None, bufsize=None, env=None):
        self.assertIs(widths.os.environ, self.parent)
        if command[0] == "/usr/bin/log":
            return self.show(command, stdin=stdin, stdout=stdout, stderr=stderr, env=env)
        if command[1] == "help":
            self.lookup.assert_called_once()
            self.assertEqual(self.calls, [])
            self.assertEqual(command, [str(self.tool), "help", "getenv"])
            self.assertEqual(env, self.expected_env)
            self.assertEqual((stdin, stdout, stderr), (subprocess.DEVNULL,) * 3)
            self.now += self.elapsed.get("help_launch", 0)
            return self.launch_help()
        if command[1] == "getenv" or command[:3] == ["xcrun", "simctl", "getenv"]:
            self.assertEqual(env, self.expected_env)
            self.assertEqual(stdin, subprocess.DEVNULL)
            self.assertEqual((stdout, stderr), (subprocess.PIPE, subprocess.DEVNULL))
            self.assertIsNone(bufsize)
            if command[0] == "xcrun":
                self.assertEqual(self.calls[-1][0], ["bootstatus", SECONDARY])
                self.assertEqual(command, ["xcrun", "simctl", "getenv", SECONDARY, "SIMULATOR_UDID"])
                return self.launch_secondary_identity(command)
            self.assertEqual(command, [str(self.tool), "getenv", PRIMARY, "SIMULATOR_UDID"])
            return self.launch_identity(command)
        self.assertIsNone(env)
        self.assertIsNone(stdin)
        if self.calls[-1][0] == ["boot", SECONDARY]:
            self.assertEqual(command, ["xcrun", "simctl", "bootstatus", SECONDARY])
        else:
            self.assertEqual(command, ["xcrun", "simctl", "bootstatus", PRIMARY])
        self.assertEqual((stdout, stderr, bufsize), (subprocess.PIPE, subprocess.STDOUT, 0))
        self.observer = current_thread()
        self.child = MagicMock()
        self.child.__enter__.return_value = self.child
        self.child.poll.return_value = None
        self.child.wait.side_effect = self.finish_observer
        self.command = command
        self.chunks = None
        return self.child

    def finish_observer(self, timeout):
        if isinstance(self.exit_status, Exception):
            raise self.exit_status
        self.child.poll.return_value = self.exit_status
        return self.exit_status

    def readable(self, readers, writers, errors, timeout):
        self.assertEqual(readers, [self.child.stdout])
        self.assertGreaterEqual(timeout, 0)
        deadline = self.now + timeout
        if self.chunks is None:
            result = self.simulate(
                self.command, check=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout
            )
            data = result.stdout
            self.chunks = iter([data] if isinstance(data, bytes) else data)
        chunk = next(self.chunks, b"")
        if callable(chunk):
            chunk = chunk()
        if chunk is None:
            self.now = deadline
            return [], [], []
        self.child.stdout.read.return_value = chunk
        return readers, [], []

    def sleep(self, seconds):
        self.sleeps.append(seconds)
        self.now += seconds + self.elapsed.get("oversleep", 0)

    def simulate(self, command, *, check, stdout, stderr, timeout, stdin=None, env=None):
        self.assertIs(widths.os.environ, self.parent)
        self.assertEqual(command[:2], ["xcrun", "simctl"])
        self.assertIsNone(stdin)
        args = command[2:]
        if args[0] == "getenv":
            self.assertEqual(args, ["getenv", SECONDARY, "SIMULATOR_UDID"])
            self.assertEqual(env, self.expected_env)
        else:
            self.assertIsNone(env)
        self.assertTrue(check)
        self.assertIn(stdout, (subprocess.PIPE, subprocess.DEVNULL))
        self.assertIn(stderr, (subprocess.STDOUT, subprocess.DEVNULL))
        if args[0] == "getenv":
            self.assertEqual((stdout, stderr), (subprocess.PIPE, subprocess.DEVNULL))
        return self.complete(command, args, timeout)

    def complete(self, command, args, timeout):
        stage = args[0]
        self.calls.append((args, timeout))
        self.now += self.elapsed.get(stage, 0)
        response = self.responses.get(stage)
        if isinstance(response, list):
            response = response.pop(0)
        if callable(response):
            response = response()
        if isinstance(response, Exception):
            raise response
        return subprocess.CompletedProcess(command, 0, stdout=response)

    def tearDown(self):
        self.assertIs(widths.os.environ, self.parent)
        for value in (PRIMARY, SECONDARY, "private output", str(self.root)):
            self.assertNotIn(value, self.log.getvalue())

    def configure_runner_basics(self):
        alias = self.root / "Pinned.app"
        alias.symlink_to(self.xcode)
        self.runner["IOS_XCODE_APP"] = str(alias)
        settings = {
            "HOME": "/private output/home",
            "USER": "runner",
            "LOGNAME": "runner",
            "TMPDIR": "/private output/tmp",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "C",
            "LC_CTYPE": "UTF-8",
        }
        self.runner.update(settings)
        self.expected_env.update(settings)

    def test_primary_child_uses_resolved_xcode_and_only_runner_basics_during_overlap(self):
        self.configure_runner_basics()
        with self.during_system_app():
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assert_identity_cleanup(killed=False)

    def test_isolated_primary_timeout_keeps_observer_and_parent_environment(self):
        error = subprocess.TimeoutExpired("private output", 30)
        with self.during_system_app(identity=error, duration=30), self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assert_identity_cleanup(killed=True)
        self.assertIn("Identity timeout: wait expired, no stdout observed", self.log.getvalue())
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_secondary_inherits_runner_environment_after_isolated_primary(self):
        widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.responses["getenv"] = SECONDARY.encode()
        widths.boot_phone(SECONDARY, "Shutdown", primary=False)
        self.launch_identity.assert_called_once()
        self.assertEqual(self.calls, [
            (["bootstatus", PRIMARY], 180),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 180),
        ])

    def test_primary_resolves_once_before_boot_and_isolates_only_identity(self):
        def lookup(*args, **kwargs):
            self.assertEqual(self.calls, [])
            self.now += 2
            return self.lookup.return_value

        self.now = 998
        self.lookup.side_effect = lookup
        with self.during_system_app():
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.lookup.assert_called_once_with(
            ["xcrun", "--find", "simctl"], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30
        )
        self.assertIn("iPhone ready in 80.000s", self.log.getvalue())

    def test_secondary_does_not_consult_primary_tool(self):
        self.responses["getenv"] = SECONDARY.encode()
        widths.boot_phone(SECONDARY, "Shutdown", primary=False)
        self.lookup.assert_not_called()
        self.assertEqual(self.calls, [
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 180),
        ])

    def test_secondary_only_isolates_identity_after_primary_shutdown_and_recheck(self):
        self.configure_runner_basics()
        self.responses["list"] = [self.devices("Booted"), self.devices("Shutdown")]
        self.responses["getenv"] = SECONDARY.encode() + b"\n"
        with patch.object(widths, "start_secondary_fixture") as fixture:
            widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_called_once_with(SECONDARY)
        self.lookup.assert_not_called()
        self.launch_identity.assert_not_called()
        self.assertEqual(self.calls, [
            (["list", "devices", "available", "-j"], 30),
            (["shutdown", PRIMARY], 60),
            (["list", "devices", "available", "-j"], 30),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 180),
        ])

    def test_isolated_secondary_identity_failure_never_retries_or_starts_fixture(self):
        self.responses["list"] = self.devices("Shutdown")
        expired = subprocess.TimeoutExpired("private output", 30, stderr=SECONDARY.encode())
        for response, error, message in [
            (expired, subprocess.TimeoutExpired, "Identity timeout: wait expired, no stdout observed"),
            (PRIMARY.encode(), ValueError, "iPhone identity mismatch"),
        ]:
            with self.subTest(error=error), patch.object(widths, "start_secondary_fixture") as fixture:
                self.calls.clear()
                self.responses["getenv"] = response
                with self.assertRaises(error):
                    widths.prepare_secondary(PRIMARY, SECONDARY)
                self.assertEqual(self.calls, [
                    (["list", "devices", "available", "-j"], 30),
                    (["boot", SECONDARY], 180),
                    (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
                ])
                self.assertIn(message, self.log.getvalue())
                self.assertNotIn("iPhone ready", self.log.getvalue())
                self.lookup.assert_not_called()
                fixture.assert_not_called()

    def test_primary_requires_absolute_xcode_selection(self):
        for selection in ("", "relative.app"):
            with self.subTest(selection=selection), patch.dict(self.runner, IOS_XCODE_APP=selection):
                with self.assertRaises(ValueError):
                    widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.lookup.assert_not_called()
        self.assertEqual(self.calls, [])

    def test_primary_lookup_failure_never_falls_back(self):
        for failure in (
            OSError("private output"),
            subprocess.CalledProcessError(1, "private output", output=self.lookup.return_value),
            subprocess.TimeoutExpired("private output", 30, output=self.lookup.return_value),
        ):
            with self.subTest(error=type(failure)):
                self.lookup.reset_mock()
                self.lookup.side_effect = failure
                with self.assertRaises(type(failure)):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                self.lookup.assert_called_once()
                self.assertEqual(self.calls, [])

    def test_primary_rejects_missing_malformed_or_untrusted_tool_before_boot(self):
        outside = self.root / "simctl"
        outside.touch(mode=0o755)
        link = self.tool.parent / "linked/simctl"
        link.parent.mkdir()
        link.symlink_to(outside)
        other = self.tool.with_name("other")
        other.touch(mode=0o755)
        alias = self.tool.parent / "alias/simctl"
        alias.parent.mkdir()
        alias.symlink_to(other)
        tool = os.fsencode(self.tool)
        for output in (
            b"", b"simctl", b"\xffprivate output", tool + b"\n\n", tool + b"\n" + tool,
            tool + b"\0", os.fsencode(self.tool.parent / "missing/simctl"), os.fsencode(outside),
            os.fsencode(link), os.fsencode(other), os.fsencode(alias),
        ):
            with self.subTest(output=output):
                self.lookup.return_value = output
                with self.assertRaises((OSError, ValueError)):
                    widths.boot_phone(PRIMARY, "Shutdown", primary=True)
                self.assertEqual(self.calls, [])

    def test_primary_rejects_nonexecutable_and_directory_before_boot(self):
        self.tool.chmod(0o644)
        with self.assertRaises(ValueError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.tool.unlink()
        self.tool.mkdir()
        with self.assertRaises(ValueError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.calls, [])

    def test_direct_primary_query_rejects_mismatch_and_nonzero_exit_after_readiness(self):
        failed = subprocess.CalledProcessError(1, "private output", output=PRIMARY.encode())
        for response, error in (
            (SECONDARY.encode(), ValueError),
            (PRIMARY.encode() + b"\n\n", ValueError),
            (failed, subprocess.CalledProcessError),
        ):
            with self.subTest(error=error):
                self.calls.clear()
                self.responses["getenv"] = response
                with self.assertRaises(error):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                self.assertEqual(self.calls, [
                    (["bootstatus", PRIMARY], 180),
                    (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
                ])
                self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_direct_primary_query_rejects_expired_wait_and_late_match_during_readiness(self):
        matched = PRIMARY.encode()
        expired = subprocess.TimeoutExpired("private output", 30, output=matched)
        for result, cause in ((expired, "wait expired"), (matched, "late success")):
            with self.subTest(cause=cause):
                self.now = 1000
                self.calls.clear()
                start = self.log.tell()
                with self.during_system_app(identity=result, duration=31), self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Shutdown", primary=True)
                log = self.log.getvalue()[start:]
                self.assertIn(f"Identity timeout: {cause}, expected identity observed", log)
                self.assertNotIn("iPhone ready", log)

    def assert_identity_cleanup(self, *, killed):
        self.launch_identity.assert_called_once()
        self.assert_query_cleanup(killed=killed)

    def assert_query_cleanup(self, *, killed):
        self.identity.poll.assert_called_once_with()
        cleanup = [call.poll()]
        if killed:
            self.identity.kill.assert_called_once_with()
            cleanup.append(call.kill())
        else:
            self.identity.kill.assert_not_called()
        cleanup.extend([call.stdout.close(), call.wait()])
        self.identity.assert_has_calls(cleanup)
        self.identity.stdout.close.assert_called_once_with()
        self.identity.wait.assert_called_once_with()

    def test_primary_launch_debits_the_identity_cap(self):
        self.elapsed = {"launch": 7, "getenv": 23}
        widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.identity.communicate.assert_called_once_with(timeout=23)
        self.assert_identity_cleanup(killed=False)
        self.assertIn("Identity timing: launch 7.000s, wait 23.000s, cleanup 0.000s, child exited", self.log.getvalue())
        self.assertIn("iPhone ready in 30.000s", self.log.getvalue())

    def test_primary_launch_debits_the_shorter_shared_deadline(self):
        self.elapsed = {"boot": 2, "bootstatus": 168, "launch": 3, "getenv": 7}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.identity.communicate.assert_called_once_with(timeout=7)
        self.assert_identity_cleanup(killed=False)
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_primary_launch_exhaustion_never_waits_for_output(self):
        for ready, launch in ((0, 30), (0, 31), (170, 10), (170, 11)):
            with self.subTest(ready=ready, launch=launch):
                self.launch_identity.reset_mock()
                self.identity.reset_mock()
                self.elapsed = {"bootstatus": ready, "launch": launch, "cleanup": 2}
                start = self.log.tell()
                with self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                self.identity.communicate.assert_not_called()
                self.assert_identity_cleanup(killed=True)
                log = self.log.getvalue()[start:]
                self.assertIn(f"launch {launch:.3f}s, wait 0.000s, cleanup 2.000s, child running", log)
                self.assertIn("Identity timeout: launch exhausted, no stdout observed", log)
                self.assertNotIn("iPhone ready", log)

    def test_launch_exhaustion_discards_even_an_exited_child_without_reading(self):
        def exited(command):
            process = self.create_identity(command)
            process.returncode = 0
            return process

        self.launch_identity.side_effect = exited
        self.elapsed = {"launch": 30}
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.identity.communicate.assert_not_called()
        self.identity.stdout.read.assert_not_called()
        self.assert_identity_cleanup(killed=False)
        self.assertIn("child exited", self.log.getvalue())
        self.assertIn("Identity timeout: launch exhausted, no stdout observed", self.log.getvalue())

    def test_wait_expiry_observes_child_before_cleanup_and_preserves_stdout(self):
        for status, state in ((None, "running"), (0, "exited"), (1, "exited")):
            with self.subTest(state=state, status=status):
                self.launch_identity.reset_mock()
                self.identity.reset_mock()
                self.elapsed = {"launch": 2, "getenv": 28, "cleanup": 3}
                error = subprocess.TimeoutExpired("private output", 28, output=PRIMARY.encode())

                def expires():
                    self.identity.returncode = status
                    return error

                self.responses["getenv"] = expires
                start = self.log.tell()
                with self.assertRaises(subprocess.TimeoutExpired) as caught:
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                self.assertIs(caught.exception, error)
                self.identity.communicate.assert_called_once_with(timeout=28)
                self.assert_identity_cleanup(killed=status is None)
                log = self.log.getvalue()[start:]
                self.assertIn(f"launch 2.000s, wait 28.000s, cleanup 3.000s, child {state}", log)
                self.assertIn("Identity timeout: wait expired, expected identity observed", log)
                self.assertNotIn("iPhone ready", log)

    def test_late_exact_match_rejected_after_wait_or_cleanup(self):
        for wait, cleanup in ((29, 0), (28, 1)):
            with self.subTest(wait=wait, cleanup=cleanup):
                self.launch_identity.reset_mock()
                self.identity.reset_mock()
                self.elapsed = {"launch": 2, "getenv": wait, "cleanup": cleanup}
                start = self.log.tell()
                with self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                self.identity.communicate.assert_called_once_with(timeout=28)
                self.assert_identity_cleanup(killed=False)
                log = self.log.getvalue()[start:]
                self.assertIn(f"launch 2.000s, wait {wait:.3f}s, cleanup {cleanup:.3f}s, child exited", log)
                self.assertIn("Identity timeout: late success, expected identity observed", log)
                self.assertNotIn("iPhone ready", log)

    def test_primary_launch_error_never_retries_or_waits(self):
        def failed(command):
            self.now += 4
            raise OSError("private output")

        self.launch_identity.side_effect = failed
        with self.assertRaises(OSError):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.launch_identity.assert_called_once()
        self.identity.communicate.assert_not_called()
        self.identity.wait.assert_not_called()
        self.assertIn("launch 4.000s, wait 0.000s, cleanup 0.000s, child unavailable", self.log.getvalue())
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_primary_wait_error_kills_and_reaps_live_child(self):
        self.responses["getenv"] = OSError("private output")
        with self.assertRaises(OSError):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assert_identity_cleanup(killed=True)
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_primary_cleanup_errors_cannot_lose_timeout_or_skip_reaping(self):
        for action in (self.identity.poll, self.identity.kill, self.identity.stdout.close):
            with self.subTest(action=action):
                self.launch_identity.reset_mock()
                self.identity.reset_mock()
                error = subprocess.TimeoutExpired("private output", 30, output=b"private output")
                self.responses["getenv"] = error
                start = self.log.tell()
                original = action.side_effect
                action.side_effect = OSError("private output")
                try:
                    with self.assertRaises(subprocess.TimeoutExpired) as caught:
                        widths.boot_phone(PRIMARY, "Booted", primary=True)
                finally:
                    action.side_effect = original
                self.assertIs(caught.exception, error)
                self.assert_identity_cleanup(killed=True)
                log = self.log.getvalue()[start:]
                self.assertIn("Identity cleanup failed", log)
                self.assertIn("Identity timeout: wait expired, other stdout observed", log)
                self.assertNotIn("iPhone ready", log)

    def test_primary_pipe_error_after_exact_match_still_reaps_and_fails(self):
        self.identity.stdout.close.side_effect = OSError("private output")
        with self.assertRaises(OSError):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assert_identity_cleanup(killed=False)
        self.assertNotIn("iPhone ready", self.log.getvalue())

    @contextmanager
    def hosted_macos(self):
        self.runner.update(GITHUB_ACTIONS="true", RUNNER_ENVIRONMENT="github-hosted", RUNNER_OS="macOS")
        self.launch_help = MagicMock()
        child = self.launch_help.return_value

        def wait(*, timeout):
            self.now += self.elapsed.get("help", 0)
            status = self.responses.get("help", 0)
            if isinstance(status, Exception):
                raise status
            child.poll.return_value = status
            return status

        def cleanup(*args):
            self.now += self.elapsed.get("help_cleanup", 0)

        child.__enter__.return_value = child
        child.__exit__.side_effect = cleanup
        child.wait.side_effect = wait
        child.poll.return_value = None
        with patch.object(widths, "sys", SimpleNamespace(platform="darwin")), redirect_stderr(self.log):
            yield child

    def test_hosted_cold_primary_loads_isolated_help_once_before_boot_within_shared_budget(self):
        self.configure_runner_basics()
        self.elapsed = {"help_launch": 2, "help": 7, "help_cleanup": 1, "boot": 2, "bootstatus": 158, "getenv": 10}
        with self.hosted_macos() as child:
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.lookup.assert_called_once()
        self.launch_help.assert_called_once()
        child.__exit__.assert_called_once()
        child.kill.assert_not_called()
        child.wait.assert_called_once_with(timeout=8)
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 170),
            (["bootstatus", PRIMARY], 168),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 10),
        ])
        self.assertIn("simctl help getenv completed in 10.000s", self.log.getvalue())
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())
        self.assert_identity_cleanup(killed=False)

    def test_hosted_help_respects_expired_or_shorter_shared_deadline(self):
        with self.hosted_macos() as child:
            tool = widths.find_primary_simctl()
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.load_getenv_help(tool, self.now)
            self.launch_help.assert_not_called()
            self.elapsed = {"help_launch": 2, "help": 2, "help_cleanup": 1}
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.load_getenv_help(tool, self.now + 4)
            self.launch_help.assert_called_once()
            child.wait.assert_called_once_with(timeout=2)
            child.__exit__.assert_called_once()
            self.assertIn("simctl help getenv timed out in 5.000s", self.log.getvalue())

    def test_hosted_help_never_replaces_overlapping_identity_or_readiness(self):
        with self.hosted_macos(), self.during_system_app(identity=SECONDARY.encode()):
            with self.assertRaisesRegex(ValueError, "Unexpected simulator"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.launch_help.assert_called_once()
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_help_absent_for_warm_primary_secondary_and_nonhosted_cold_primary(self):
        with self.hosted_macos():
            widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.responses["getenv"] = SECONDARY.encode()
            widths.boot_phone(SECONDARY, "Shutdown", primary=False)
            self.runner["RUNNER_ENVIRONMENT"] = "self-hosted"
            self.responses["getenv"] = PRIMARY.encode()
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.launch_help.assert_not_called()
        self.assertNotIn("help getenv", self.log.getvalue())

    def assert_help_failure(self, error, outcome, seconds):
        self.calls.clear()
        start = self.log.tell()
        with self.assertRaises(error):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.lookup.assert_called_once()
        self.lookup.reset_mock()
        self.launch_help.assert_called_once()
        self.launch_identity.assert_not_called()
        self.assertEqual(self.calls, [])
        self.show.assert_not_called()
        self.assertEqual(self.log.getvalue()[start:].splitlines(), [
            "Initial iPhone state: Shutdown",
            f"simctl help getenv {outcome} in {seconds:.3f}s",
        ])

    def test_hosted_help_launch_error_or_nonzero_exit_stops_before_boot(self):
        with self.hosted_macos() as child:
            self.launch_help.side_effect = OSError("private output")
            self.assert_help_failure(OSError, "failed", 0)
            child.__enter__.assert_not_called()
        with self.hosted_macos() as child:
            self.responses["help"] = 73
            self.assert_help_failure(subprocess.CalledProcessError, "failed", 0)
            child.kill.assert_not_called()
            child.__exit__.assert_called_once()

    def test_hosted_help_exhausted_launch_kills_and_reaps_without_wait_budget(self):
        with self.hosted_macos() as child:
            self.elapsed = {"help_launch": 10, "help_cleanup": 2}
            self.assert_help_failure(subprocess.TimeoutExpired, "timed out", 12)
            child.wait.assert_not_called()
            child.kill.assert_called_once_with()
            child.__exit__.assert_called_once()

    def test_hosted_help_wait_failures_kill_and_reap_without_retry(self):
        timeout = subprocess.TimeoutExpired("private output", 7, output=PRIMARY.encode())
        for error, outcome in ((timeout, "timed out"), (OSError("private output"), "failed")):
            with self.subTest(outcome=outcome), self.hosted_macos() as child:
                self.elapsed = {"help_launch": 3, "help": 7}
                self.responses["help"] = error
                self.assert_help_failure(type(error), outcome, 10)
                child.wait.assert_called_once_with(timeout=7)
                child.kill.assert_called_once_with()
                child.__exit__.assert_called_once()

    def test_hosted_help_rejects_late_wait_and_late_cleanup(self):
        for wait, cleanup in ((9, 0), (8, 1)):
            with self.subTest(cleanup=cleanup), self.hosted_macos() as child:
                self.elapsed = {"help_launch": 2, "help": wait, "help_cleanup": cleanup}
                self.assert_help_failure(subprocess.TimeoutExpired, "timed out", 11)
                child.wait.assert_called_once_with(timeout=8)
                child.kill.assert_not_called()
                child.__exit__.assert_called_once()

    def test_hosted_help_cleanup_errors_fail_closed(self):
        for action in ("poll", "kill", "__exit__"):
            with self.subTest(action=action), self.hosted_macos() as child:
                self.responses["help"] = 0
                if action == "kill":
                    self.responses["help"] = subprocess.TimeoutExpired("private output", 10)
                getattr(child, action).side_effect = OSError("private output")
                self.assert_help_failure(OSError, "failed", 0)
                child.__exit__.assert_called_once()

    @contextmanager
    def hosted_query(self):
        self.identity.pid = 43210
        self.elapsed = {"launch": 2, "getenv": 28, "cleanup": 3}
        self.expired = subprocess.TimeoutExpired("private output", 28)
        self.responses["getenv"] = self.expired
        reader = self.show.return_value
        reader.__enter__.return_value = reader
        reader.returncode = 0
        reader.communicate.return_value = (b"", None)
        with self.hosted_macos():
            with patch.object(widths.time, "time", lambda: 1704067200.25 + self.now - 1000):
                yield reader

    def record(self, message, **fields):
        record = {
            "processID": 43210, "processImagePath": str(self.tool), "eventType": "logEvent",
            "timestamp": "2024-01-01 08:00:10.123456+0800", "eventMessage": message,
        }
        record.update(fields)
        return json.dumps(record).encode() + b"\n"

    def assert_hosted_timeout(self, activity, outcome):
        start = self.log.tell()
        with self.assertRaises(subprocess.TimeoutExpired) as caught:
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assertIs(caught.exception, self.expired)
        lines = self.log.getvalue()[start:].splitlines()
        self.assertEqual(lines[-4], f"Identity log outcome: {outcome}")
        self.assertEqual([line for line in lines if line.startswith("Identity log")], [lines[-4], lines[-1]])
        self.assertEqual(self.log.getvalue()[start:].splitlines()[-3:], [
            "simctl getenv timed out after 33.000s (limit 30s)",
            "Identity timeout: wait expired, no stdout observed",
            f"Identity log: {activity}",
        ])
        self.assertNotIn("43210", self.log.getvalue())

    def test_hosted_identity_log_scopes_one_read_after_reaping_and_preserves_timing(self):
        with self.hosted_query() as reader:
            def show(*args, **kwargs):
                self.assert_identity_cleanup(killed=True)
                self.assertEqual(self.identity.returncode, -9)
                self.now += 2
                return reader

            self.show.side_effect = show
            data = (
                self.record(f"activating connection: name=com.apple.CoreSimulator.CoreSimulatorService {PRIMARY}")
                + self.record("device lookup private output", timestamp="2024-01-01 00:00:02.250001+0000")
                + self.record(f"posix_spawn {SECONDARY}")
                + self.record("XPC request timed out", messageType="Error", timestamp="2024-01-01 00:00:30.249999+0000")
                + self.record("spawn private output")
            )
            reader.communicate.return_value = (data, None)
            self.assert_hosted_timeout(
                "service connection, device lookup, spawn, IPC timeout, error", "recognized activity"
            )
            self.show.assert_called_once_with([
                "/usr/bin/log", "show", "--style", "ndjson", "--info", "--debug",
                "--last", "1m", "--predicate",
                f'processIdentifier == 43210 AND processImagePath == "{self.tool}" '
                'AND date >= CAST(725760002.250000000, "NSDate") AND date < CAST(725760030.250000000, "NSDate")',
            ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env={})
            reader.communicate.assert_called_once_with(timeout=8)
            reader.__exit__.assert_called_once()

    def test_hosted_identity_log_rejects_reused_pid_other_images_and_malformed_records(self):
        with self.hosted_query() as reader:
            data = b"\xffprivate output\nnull\n{}\n" + self.record("private output")
            data += self.record("spawn").replace(b"{", b'{"processID": 123,')
            for fields in (
                {"processID": 43211}, {"processID": "43210"}, {"processID": 43210.0},
                {"processIdentifier": 43211}, {"pid": 43211}, {"process": "other"},
                {"processImagePath": "/other/simctl"},
                {"processImagePath": None}, {"eventType": "lossEvent"}, {"timestamp": None},
                {"timestamp": "2024-01-01 00:00:10.000000"}, {"timestamp": "private output"},
                {"timestamp": "2024-01-01 00:00:02.249999+0000"},
                {"timestamp": "2024-01-01 00:00:30.250001+0000"},
                {"timestamp": "2024-01-01 00:00:32.000000+0000"},
            ):
                data += self.record("spawn private output", messageType="Error", **fields)
            reader.communicate.return_value = (data + self.record(["spawn"]), None)
            self.assert_hosted_timeout("unclassified", "matched but unclassified activity")
            self.show.assert_called_once()

    def test_hosted_identity_log_failure_preserves_original_timeout(self):
        with self.hosted_query() as reader:
            for failure in (PermissionError("private output"), RuntimeError("private output"), None):
                with self.subTest(error=type(failure)):
                    self.show.reset_mock()
                    self.show.side_effect = failure
                    reader.returncode = 1
                    reader.communicate.return_value = (self.record("spawn private output"), None)
                    outcome = "nonzero exit" if failure is None else "launch failure"
                    self.assert_hosted_timeout("unavailable", outcome)
                    self.show.assert_called_once()

    def test_hosted_identity_log_timeout_discards_partial_records_and_reaps_reader(self):
        with self.hosted_query() as reader:
            reader.poll.return_value = None
            reader.communicate.side_effect = subprocess.TimeoutExpired("private output", 10, self.record("spawn"))
            self.assert_hosted_timeout("unavailable", "wait timeout")
            self.show.assert_called_once()
            reader.communicate.assert_called_once_with(timeout=10)
            reader.kill.assert_called_once_with()
            reader.__exit__.assert_called_once()

    def test_hosted_identity_log_requires_live_child_valid_pid_and_successful_reap(self):
        with self.hosted_query():
            for pid in (None, 0, -1, True, "43210"):
                self.identity.pid = pid
                self.assert_hosted_timeout("unavailable", "ineligible query")
            self.identity.pid = 43210

            def exited():
                self.identity.returncode = 0
                return self.expired

            self.responses["getenv"] = exited
            self.assert_hosted_timeout("unavailable", "ineligible query")
            self.responses["getenv"] = self.expired
            self.identity.wait.side_effect = OSError("private output")
            with self.assertRaises(subprocess.TimeoutExpired) as caught:
                widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.assertIs(caught.exception, self.expired)
            self.show.assert_not_called()

    def test_hosted_identity_log_skips_uncertain_clock_and_exhausted_reader_launch(self):
        with self.hosted_query() as reader:
            with patch.object(widths.time, "time", side_effect=OSError("private output")):
                self.assert_hosted_timeout("unavailable", "ineligible query")
            self.show.assert_not_called()

            def slow_launch(*args, **kwargs):
                self.now += 10
                return reader

            self.show.side_effect = slow_launch
            reader.poll.return_value = None
            self.assert_hosted_timeout("unavailable", "budget exhausted at launch")
            self.show.assert_called_once()
            reader.communicate.assert_not_called()
            reader.kill.assert_called_once_with()
            reader.__exit__.assert_called_once()

    def test_identity_log_distinguishes_empty_or_rejected_records_from_a_match(self):
        with self.hosted_query() as reader:
            rejected = (
                b"\xffprivate output\n{}\n"
                + self.record("spawn", timestamp="2024-01-01 00:00:30.250000+0000")
                + self.record("spawn", timestamp="2024-01-01 00:00:02.249999+0000")
                + self.record("spawn", pid=43211)
                + self.record("spawn", processImagePath="/private output/simctl")
                + self.record("spawn").replace(b"{", b'{"timestamp":null,')
                + self.record(["spawn"])
            )
            for data in (b"", rejected):
                with self.subTest(empty=not data):
                    self.show.reset_mock()
                    self.now = 1000
                    reader.communicate.return_value = (data, None)
                    self.assert_hosted_timeout("unclassified", "no matching records")
                    self.show.assert_called_once()
                    reader.__exit__.assert_called_once()

    def test_identity_log_reader_error_terminates_live_reader_without_retry(self):
        with self.hosted_query() as reader:
            reader.poll.return_value = None
            reader.communicate.side_effect = OSError("private output")
            self.assert_hosted_timeout("unavailable", "reader error")
            self.show.assert_called_once()
            reader.communicate.assert_called_once_with(timeout=10)
            reader.kill.assert_called_once_with()
            reader.__exit__.assert_called_once()

    def test_identity_log_cleanup_errors_discard_activity_and_preserve_timeout(self):
        with self.hosted_query() as reader:
            reader.communicate.return_value = (self.record("spawn private output"), None)
            reader.poll.return_value = None
            for action in (reader.poll, reader.kill, reader.__exit__):
                with self.subTest(action=action):
                    self.show.reset_mock()
                    self.now = 1000
                    action.side_effect = OSError("private output")
                    try:
                        self.assert_hosted_timeout("unavailable", "reader error")
                    finally:
                        action.side_effect = None
                    self.show.assert_called_once()
                    reader.kill.assert_called_once_with()
                    reader.__exit__.assert_called_once()

    def test_identity_log_late_reader_completion_never_classifies_stdout(self):
        with self.hosted_query() as reader:
            def complete(*, timeout):
                self.now += timeout + 1
                return self.record("spawn private output"), None

            reader.communicate.side_effect = complete
            with patch.object(widths.IdentityLog, "classify") as classify:
                self.assert_hosted_timeout("unavailable", "late completion")
                classify.assert_not_called()
            reader.communicate.assert_called_once_with(timeout=10)
            reader.__exit__.assert_called_once()

    def test_identity_log_late_final_record_discards_all_matching_activity(self):
        with self.hosted_query() as reader:
            parse = json.loads

            def slow_parse(line, **options):
                self.now += 6
                return parse(line, **options)

            for last in (self.record("spawn"), b"private output\n"):
                with self.subTest(malformed=not last.startswith(b"{")):
                    self.show.reset_mock()
                    self.now = 1000
                    reader.communicate.return_value = (self.record("device lookup") + last, None)
                    with patch.object(widths.json, "loads", side_effect=slow_parse) as loads:
                        self.assert_hosted_timeout("unavailable", "late completion")
                        self.assertEqual(loads.call_count, 2)
                    self.show.assert_called_once()
                    reader.__exit__.assert_called_once()

    def test_identity_log_absent_on_success_secondary_timeout_and_nonhosted_run(self):
        with self.hosted_query():
            self.elapsed.clear()
            self.responses["getenv"] = PRIMARY.encode()
            widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.responses["getenv"] = self.expired
            self.elapsed["getenv"] = 30
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(SECONDARY, "Shutdown", primary=False)
            self.runner["RUNNER_ENVIRONMENT"] = "self-hosted"
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.show.assert_not_called()
            self.assertNotIn("Identity log:", self.log.getvalue())
            self.assertNotIn("Identity log outcome:", self.log.getvalue())

    def test_observer_fails_while_identity_child_is_exiting(self):
        finished = Event()
        with self.during_system_app(tail=b"Data Migration Failed"):
            identify = self.responses["getenv"]

            def exit_after_observer():
                self.child.__exit__.side_effect = lambda *_: finished.set()
                output = identify()
                self.assertTrue(finished.wait(5))
                return output

            self.responses["getenv"] = exit_after_observer
            with self.assertRaisesRegex(ValueError, "Incomplete simulator boot"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assert_identity_cleanup(killed=False)
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_shutdown_primary_boots_once_and_spends_one_budget(self):
        self.elapsed = {"boot": 155, "getenv": 10, "bootstatus": 12}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 25),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 13),
        ])
        for stage in ("boot", "getenv", "bootstatus"):
            self.assertIn(f"simctl {stage} completed", self.log.getvalue())
        self.assertEqual(self.sleeps, [])
        self.assertIn("177.000s", self.log.getvalue())

    def test_cold_primary_waits_for_identity_window_after_early_readiness(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "getenv": 5}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 178),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertIn("iPhone ready in 155.000s", self.log.getvalue())

    def test_cold_primary_late_wake_shortens_identity_timeout(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "oversleep": 4, "getenv": 26}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual(self.calls[-1], (["getenv", PRIMARY, "SIMULATOR_UDID"], 26))
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_cold_primary_never_starts_identity_after_window_expires(self):
        self.elapsed = {"boot": 2, "bootstatus": 90, "oversleep": 31}
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [58])
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_cold_primary_stops_immediately_on_early_readiness_failure(self):
        self.elapsed = {"boot": 2, "bootstatus": 90}
        self.responses["bootstatus"] = subprocess.CalledProcessError(1, "private output")
        with self.assertRaises(subprocess.CalledProcessError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [])
        self.assertEqual(self.now, 1092)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_booted_primary_checks_identity_and_readiness_without_booting(self):
        self.elapsed = {"bootstatus": 8}
        widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assertEqual(self.calls, [
            (["bootstatus", PRIMARY], 180),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertEqual(self.sleeps, [])
        self.assertIn("iPhone ready in 8.000s", self.log.getvalue())
        self.assertIn("Identity trigger: ready, observer running: no", self.log.getvalue())

    @contextmanager
    def observe_until_window(self, *, identity, status=b"private output", duration=30):
        started = Event()
        release = Event()
        self.elapsed = {"boot": 3, "getenv": duration}

        def observe():
            self.observer = current_thread()
            started.set()
            self.assertTrue(release.wait(5))
            return status

        def reach_window(signal, timeout):
            self.assertTrue(started.wait(5))
            self.assertEqual(timeout, 147)
            self.now += timeout
            return signal.is_set()

        def identify():
            self.assertTrue(started.is_set())
            release.set()
            return identity

        self.responses.update(bootstatus=observe, getenv=identify)
        with patch.object(StartupSignal, "wait", reach_window):
            yield

    @contextmanager
    def overlapping_primary(self, *, identity=PRIMARY.encode(), status=b"private output", duration=30):
        with self.observe_until_window(identity=identity, status=status, duration=duration):
            yield
        self.assertFalse(self.observer.is_alive())
        self.assertEqual(self.sleeps, [])
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 177),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])

    def test_slow_primary_readiness_overlaps_identity_until_the_deadline(self):
        with self.overlapping_primary():
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())
        self.assertIn("Identity trigger: final window, observer running: yes", self.log.getvalue())

    def stage_system_app(self, *, identity, tail=b"", duration=5):
        started = Event()
        self.elapsed = {"boot": 2, "bootstatus": 70, "getenv": duration}

        def complete_record():
            self.assertFalse(self.signal.is_set())
            self.now += 3
            return b"\n"

        def repeat_record():
            self.assertTrue(self.signal.is_set())
            return SYSTEM_APP

        def finish():
            self.assertTrue(started.wait(5))
            self.assertIs(widths.os.environ, self.parent)
            return tail

        def identify():
            self.assertTrue(self.observer.is_alive())
            self.assertEqual(self.now, 1075 + duration)
            started.set()
            return identity

        self.responses["bootstatus"] = (
            b"private output\n[2026-12-01 00:01:13 +0000] Stat",
            SYSTEM_APP[4:-1] + b"\r",
            complete_record,
            repeat_record,
            finish,
        )
        self.responses["getenv"] = identify

    @contextmanager
    def during_system_app(self, *, tail=b"", identity=PRIMARY.encode(), duration=5):
        self.stage_system_app(identity=identity, tail=tail, duration=duration)
        yield
        self.assertFalse(self.observer.is_alive())
        self.child.__exit__.assert_called_once()
        self.assertEqual(self.calls, [
            (["boot", PRIMARY], 180),
            (["bootstatus", PRIMARY], 178),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertEqual(self.sleeps, [])
        self.assertIn("Identity trigger: system app, observer running: yes", self.log.getvalue())
        self.assertNotIn("Status=", self.log.getvalue())

    def test_one_early_query_on_fragmented_and_repeated_system_app_records(self):
        with self.during_system_app():
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertIn("iPhone ready in 80.000s", self.log.getvalue())
        self.child.kill.assert_not_called()

    def test_system_app_hint_cannot_override_nonzero_exit(self):
        self.exit_status = 1
        with self.during_system_app(), self.assertRaises(subprocess.CalledProcessError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_system_app_hint_cannot_override_migration_failure(self):
        with self.during_system_app(tail=b"Data Migration Failed"), self.assertRaisesRegex(ValueError, "Incomplete"):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_failed_early_identity_still_joins_observer(self):
        with self.during_system_app(identity=SECONDARY.encode()), self.assertRaisesRegex(ValueError, "Unexpected"):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.child.wait.assert_called_once()

    def test_early_query_cannot_borrow_time_from_readiness(self):
        with self.during_system_app(duration=31), self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertIn("simctl getenv timed out after 31.000s", self.log.getvalue())

    def test_identity_wait_timeout_reports_only_observed_stdout(self):
        expected = PRIMARY.encode()
        for output, category in [
            (None, "no stdout observed"),
            (b"", "no stdout observed"),
            (expected, "expected identity observed"),
            (expected + b"\n", "expected identity observed"),
            (expected[:-1], "other stdout observed"),
            (expected + b"\n\n", "other stdout observed"),
            (expected + b"\nprivate output", "other stdout observed"),
            (SECONDARY.encode(), "other stdout observed"),
            (b"\xff\x00private output", "other stdout observed"),
            (b"\r\n", "other stdout observed"),
        ]:
            with self.subTest(category=category):
                error = subprocess.TimeoutExpired("private output", 30, output=output, stderr=expected)
                self.check_identity_timeout(error, "wait expired", category)

    def test_late_identity_success_reports_stdout_but_never_starts_tests(self):
        for output, category in [
            (b"", "no stdout observed"),
            (PRIMARY.encode() + b"\r\n", "expected identity observed"),
            (b"\xffprivate output", "other stdout observed"),
        ]:
            with self.subTest(category=category):
                self.check_identity_timeout(output, "late success", category)

    def check_identity_timeout(self, response, cause, category):
        self.calls.clear()
        self.elapsed["getenv"] = 33
        self.responses["getenv"] = response
        start = self.log.tell()
        errors = io.StringIO()
        with redirect_stderr(errors), patch.object(widths, "run") as suite:
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(PRIMARY, "Booted", primary=True)
            suite.assert_not_called()
        self.assertEqual(self.calls, [
            (["bootstatus", PRIMARY], 180),
            (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
        ])
        self.assertEqual(errors.getvalue(), "")
        child = "running" if cause == "wait expired" else "exited"
        self.assertEqual(self.log.getvalue()[start:].splitlines(), [
            "Initial iPhone state: Booted",
            "simctl bootstatus completed in 0.000s",
            "Identity trigger: ready, observer running: no",
            f"Identity timing: launch 0.000s, wait 33.000s, cleanup 0.000s, child {child}",
            "simctl getenv timed out after 33.000s (limit 30s)",
            f"Identity timeout: {cause}, {category}",
        ])

    def test_identity_wait_timeout_with_a_match_still_reaps_timed_out_observer(self):
        error = subprocess.TimeoutExpired("private output", 30, output=PRIMARY.encode())
        with self.during_system_app(identity=error, duration=33, tail=None):
            with self.assertRaises(subprocess.TimeoutExpired) as failure:
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertIs(failure.exception, error)
        self.child.kill.assert_called_once()
        self.assertIn("Identity timeout: wait expired, expected identity observed", self.log.getvalue())
        self.assertIn("Last reported boot phase: system app", self.log.getvalue())
        self.assertNotIn("iPhone ready", self.log.getvalue())

    def test_late_secondary_identity_match_stops_before_readiness_and_fixture(self):
        self.responses["list"] = self.devices("Shutdown")
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"boot": 155, "getenv": 26}
        with patch.object(widths, "start_secondary_fixture") as fixture:
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_not_called()
        self.assertEqual(self.calls, [
            (["list", "devices", "available", "-j"], 30),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 25),
        ])
        self.assertIn("Identity timeout: late success, expected identity observed", self.log.getvalue())

    def test_reader_timeout_after_system_app_kills_child_and_keeps_phase(self):
        with self.during_system_app(tail=None, duration=0), self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.child.kill.assert_called_once()
        self.assertEqual(self.now, 1180)
        self.assertIn("Last reported boot phase: system app", self.log.getvalue())

    def test_cold_primary_ignores_malformed_terminal_and_unterminated_records(self):
        def eof():
            self.assertFalse(self.signal.is_set())
            return b""

        self.responses["bootstatus"] = (
            b"private output " + SYSTEM_APP,
            SYSTEM_APP.replace(b"NO", b"YES"),
            b"Status=4, isTerminal=NO, Elapsed=bad.\n",
            SYSTEM_APP.rstrip(),
            eof,
        )
        self.elapsed = {"boot": 2, "bootstatus": 60}
        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.sleeps, [88])
        self.assertIn("Identity trigger: final window, observer running: no", self.log.getvalue())

    def test_silent_or_partial_observer_times_out_and_joins(self):
        for chunks, phase in [((None,), "unavailable"), ((b"private output", None), "unknown")]:
            with self.subTest(phase=phase):
                self.calls.clear()
                with self.overlapping_primary(status=chunks, duration=5), self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Shutdown", primary=True)
                self.child.kill.assert_called_once()
                self.child.__exit__.assert_called_once()
                self.assertIn("Identity trigger: final window, observer running: yes", self.log.getvalue())
                self.assertIn(f"Last reported boot phase: {phase}", self.log.getvalue())

    def test_eof_does_not_extend_wait_or_lose_timeout_phase(self):
        self.responses["bootstatus"] = b"Status=2, isTerminal=NO, Elapsed=00:45.\n"
        self.elapsed = {"boot": 3, "bootstatus": 45}
        self.exit_status = subprocess.TimeoutExpired("private output", 132)
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.child.wait.assert_called_once_with(timeout=132)
        self.child.kill.assert_called_once()
        self.child.__exit__.assert_called_once()
        self.assertIn("Last reported boot phase: data migration", self.log.getvalue())

    def test_late_boot_does_not_dispatch_before_observer_launch(self):
        release = Event()
        self.elapsed["boot"] = 155

        def reach_window(signal, timeout):
            if signal is self.signal:
                self.assertEqual(timeout, 0)
                return False
            self.assertEqual(timeout, 25)
            release.set()
            return Event.wait(signal, 5)

        def fail_launch(*args, **kwargs):
            self.assertTrue(release.wait(5))
            raise OSError("private output")

        with patch.object(StartupSignal, "wait", reach_window), patch.object(widths.subprocess, "Popen", fail_launch):
            with self.assertRaises(OSError):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual(self.calls, [(["boot", PRIMARY], 180)])

    def test_exited_observer_failure_precedes_a_buffered_hint(self):
        def buffered_output():
            self.child.poll.return_value = 1
            return SYSTEM_APP

        self.exit_status = 1
        self.responses["bootstatus"] = (buffered_output,)
        with self.assertRaises(subprocess.CalledProcessError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])
        self.assertEqual(self.sleeps, [])

    def test_migration_failure_in_same_read_as_hint_stops_before_identity(self):
        self.responses["bootstatus"] = (b"Data Migra", b"tion Failed\n" + SYSTEM_APP)
        with self.assertRaisesRegex(ValueError, "Incomplete"):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_migration_failure_status_rejects_each_readiness_path(self):
        self.responses["bootstatus"] = b"Status=3, isTerminal=YES, Elapsed=00:27.\n"
        for phone, state in [(PRIMARY, "Shutdown"), (PRIMARY, "Booted"), (SECONDARY, "Shutdown")]:
            self.responses["getenv"] = phone.encode()
            with self.subTest(phone=phone, state=state), self.assertRaisesRegex(ValueError, "Incomplete"):
                widths.boot_phone(phone, state, primary=phone == PRIMARY)

    def test_primary_rejects_migration_failure_after_identity_started(self):
        with self.overlapping_primary(status=b"Data Migration Failed"):
            with self.assertRaisesRegex(ValueError, "Incomplete simulator boot"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_primary_joins_readiness_even_if_overlapping_identity_fails(self):
        with self.overlapping_primary(identity=SECONDARY.encode()):
            with self.assertRaisesRegex(ValueError, "Unexpected simulator"):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_overlapping_primary_checks_reject_late_success(self):
        with self.overlapping_primary(duration=31):
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(PRIMARY, "Shutdown", primary=True)

    def test_unexpected_state_or_invalid_target_stops_before_any_command(self):
        for phone, state in [(PRIMARY, "private output"), (PRIMARY, None), ("booted", "Shutdown")]:
            with self.subTest(state=state), self.assertRaises(ValueError):
                widths.boot_phone(phone, state, primary=True)
        self.assertEqual(self.calls, [])

    def test_primary_identity_failure_rejects_a_ready_phone(self):
        for identity in (b"", SECONDARY.encode(), PRIMARY.encode() + b"\nprivate output"):
            self.responses["getenv"] = identity
            self.calls.clear()
            with self.assertRaises(ValueError):
                widths.boot_phone(PRIMARY, "Booted", primary=True)
            self.assertEqual(self.calls, [
                (["bootstatus", PRIMARY], 180),
                (["getenv", PRIMARY, "SIMULATOR_UDID"], 30),
            ])

    def test_secondary_identity_failure_stops_before_bootstatus(self):
        with self.assertRaises(ValueError):
            widths.boot_phone(SECONDARY, "Shutdown", primary=False)
        self.assertEqual(self.calls, [
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
        ])

    def test_migration_failure_rejects_successful_bootstatus(self):
        self.responses["bootstatus"] = b"private output\n  Data Migration Failed\r\n"
        with self.assertRaises(ValueError):
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.assertEqual([args[0] for args, _ in self.calls], ["boot", "bootstatus"])

    def test_bootstatus_timeout_reports_only_the_last_phase(self):
        first = b"Status=2, isTerminal=NO, Elapsed=00:12.\nWaiting on Data Migration\n"
        last = b"Status=4, isTerminal=NO, Elapsed=02:54.\nWaiting on System App\n"
        output = first + last + PRIMARY.encode() + b" private output"
        self.responses["bootstatus"] = subprocess.TimeoutExpired("bootstatus", 180, output=output)
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        log = self.log.getvalue()
        self.assertIn("Last reported boot phase: system app", log)
        self.assertNotIn("migration", log.lower())
        self.assertNotIn("Status=", log)
        self.assertNotIn("Waiting on", log)

    def test_bootstatus_timeout_with_unknown_or_missing_progress(self):
        unknown = b"Status=2, isTerminal=NO\nStatus=97, isTerminal=NO\nprivate output"
        for output, phase in [(unknown, "unknown"), (None, "unavailable"), (b"", "unavailable")]:
            with self.subTest(phase=phase):
                start = self.log.tell()
                self.responses["bootstatus"] = subprocess.TimeoutExpired("bootstatus", 180, output=output)
                with self.assertRaises(subprocess.TimeoutExpired):
                    widths.boot_phone(PRIMARY, "Booted", primary=True)
                log = self.log.getvalue()[start:]
                self.assertIn(f"Last reported boot phase: {phase}", log)
                self.assertNotIn("97", log)

    def test_late_bootstatus_reports_progress_but_still_fails(self):
        self.elapsed["bootstatus"] = 181
        self.responses["bootstatus"] = b"Status=4294967295, isTerminal=YES\nFinished\nprivate output"
        with self.assertRaises(subprocess.TimeoutExpired):
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.assertIn("Last reported boot phase: finished", self.log.getvalue())
        self.assertEqual([args[0] for args, _ in self.calls], ["bootstatus"])

    def test_subprocess_failures_stop_at_failed_stage_without_retry(self):
        self.check_failures(PRIMARY, ["boot", "bootstatus", "getenv"])
        self.check_failures(SECONDARY, ["boot", "getenv", "bootstatus"])

    def check_failures(self, phone, stages):
        self.responses["getenv"] = phone.encode()
        for index, stage in enumerate(stages):
            errors = [
                OSError("private output"),
                subprocess.CalledProcessError(1, "private output"),
                subprocess.TimeoutExpired("private output", 1),
            ]
            for error in errors:
                self.calls.clear()
                with self.subTest(stage=stage, error=type(error)), patch.dict(self.responses, {stage: error}):
                    with self.assertRaises(type(error)):
                        widths.boot_phone(phone, "Shutdown", primary=phone == PRIMARY)
                    self.assertEqual([args[0] for args, _ in self.calls], stages[:index + 1])

    def test_primary_deadline_can_prevent_or_interrupt_identity(self):
        self.check_deadline(PRIMARY, [
            ({"boot": 180}, 1),
            ({"boot": 181}, 1),
            ({"getenv": 31}, 3),
            ({"boot": 160, "bootstatus": 20}, 2),
            ({"boot": 160, "bootstatus": 21}, 2),
            ({"boot": 140, "bootstatus": 30, "getenv": 11}, 3),
        ])

    def test_secondary_deadline_can_prevent_or_interrupt_readiness(self):
        self.check_deadline(SECONDARY, [
            ({"boot": 180}, 1),
            ({"boot": 181}, 1),
            ({"getenv": 31}, 2),
            ({"boot": 160, "getenv": 20}, 2),
            ({"boot": 160, "getenv": 21}, 2),
            ({"boot": 140, "getenv": 10, "bootstatus": 31}, 3),
        ])

    def check_deadline(self, phone, cases):
        self.responses["getenv"] = phone.encode()
        for elapsed, count in cases:
            self.elapsed = elapsed
            self.calls.clear()
            with self.subTest(elapsed=elapsed), self.assertRaises(subprocess.TimeoutExpired):
                widths.boot_phone(phone, "Shutdown", primary=phone == PRIMARY)
            self.assertEqual(len(self.calls), count)

    def devices(self, primary_state, secondary_state="Shutdown", runtime="ios"):
        devices = {"ios": [{"udid": PRIMARY, "isAvailable": True, "state": primary_state}]}
        devices.setdefault(runtime, []).append({"udid": SECONDARY, "isAvailable": True, "state": secondary_state})
        return json.dumps({"devices": devices})

    def test_secondary_requires_matching_runtime_and_confirmed_shutdown(self):
        booted = self.devices("Booted")
        for states, stages in [
            ([booted, booted], ["list", "shutdown", "list"]),
            ([self.devices("Shutdown", "Booted")], ["list"]),
            ([self.devices("Shutdown", runtime="other")], ["list"]),
            ([self.devices("Booting")], ["list"]),
        ]:
            self.calls.clear()
            self.responses["list"] = states
            with patch.object(widths, "start_secondary_fixture") as fixture:
                with self.assertRaises(ValueError):
                    widths.prepare_secondary(PRIMARY, SECONDARY)
                fixture.assert_not_called()
            self.assertEqual([args[0] for args, _ in self.calls], stages)

    def check_hosted_secondary(self, *, error=None, identity_limit=30, launch_only=False):
        self.calls.clear()
        self.launch_secondary_identity.reset_mock()
        self.identity.reset_mock()
        self.now = 1000
        self.responses["list"] = [self.devices("Booted"), self.devices("Shutdown")]
        start = self.log.tell()

        def ready(phone):
            self.assertFalse(self.observer.is_alive())
            self.assertIn("iPhone ready", self.log.getvalue()[start:])

        with self.hosted_macos(), patch.object(widths, "start_secondary_fixture", side_effect=ready) as fixture:
            if error is None:
                widths.prepare_secondary(PRIMARY, SECONDARY)
                fixture.assert_called_once_with(SECONDARY)
            else:
                with self.assertRaises(error):
                    widths.prepare_secondary(PRIMARY, SECONDARY)
                fixture.assert_not_called()
                self.assertNotIn("iPhone ready", self.log.getvalue()[start:])
        self.assertFalse(self.observer.is_alive())
        self.child.__exit__.assert_called_once()
        self.lookup.assert_not_called()
        self.launch_help.assert_not_called()
        self.launch_identity.assert_not_called()
        self.show.assert_not_called()
        self.assertNotIn("Identity log", self.log.getvalue()[start:])
        if identity_limit is not None or launch_only:
            self.launch_secondary_identity.assert_called_once()
        else:
            self.launch_secondary_identity.assert_not_called()
        expected = [
            (["list", "devices", "available", "-j"], 30),
            (["shutdown", PRIMARY], 60),
            (["list", "devices", "available", "-j"], 30),
            (["boot", SECONDARY], 180),
            (["bootstatus", SECONDARY], 180 - self.elapsed["boot"]),
        ]
        if identity_limit is not None:
            expected.append((["getenv", SECONDARY, "SIMULATOR_UDID"], identity_limit))
            self.identity.communicate.assert_called_once_with(timeout=identity_limit)
        else:
            self.identity.communicate.assert_not_called()
        self.assertEqual(self.calls, expected)

    def test_ios_workflow_passes_cache_outcome_to_both_startup_steps(self):
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/apple.yml"
        ios = workflow.read_text().split("\n  ios:\n", 1)[1]
        steps = ios.split("\n      - ")
        prepare = next(step for step in steps if "xcrun simctl runtime dyld_shared_cache update --all" in step)
        self.assertIn("        id: runtime_cache\n", prepare)
        for invocation in ("boot_phone(", "python3 -u scripts/generator_widths.py"):
            step = next(step for step in steps if invocation in step)
            self.assertLess(steps.index(prepare), steps.index(step))
            self.assertIn("          IOS_RUNTIME_CACHE_OUTCOME: ${{ steps.runtime_cache.outcome }}\n", step)

    def check_prepared_startup(self, phone, *, error=None, identity_limit=30):
        self.runner["IOS_RUNTIME_CACHE_OUTCOME"] = "success"
        self.calls.clear()
        self.sleeps.clear()
        self.lookup.reset_mock()
        self.launch_identity.reset_mock()
        self.identity.reset_mock()
        self.now = 1000
        self.elapsed.update(help=4, boot=3)
        start = self.log.tell()
        if phone == SECONDARY:
            self.check_hosted_secondary(error=error, identity_limit=identity_limit)
        else:
            with self.hosted_macos():
                if error is None:
                    widths.boot_phone(PRIMARY, "Shutdown", primary=True)
                else:
                    with self.assertRaises(error):
                        widths.boot_phone(PRIMARY, "Shutdown", primary=True)
            self.lookup.assert_called_once()
            self.launch_help.assert_called_once()
            self.assertFalse(self.observer.is_alive())
            self.child.__exit__.assert_called_once()
            expected = [(["boot", PRIMARY], 176), (["bootstatus", PRIMARY], 173)]
            if identity_limit is None:
                self.launch_identity.assert_not_called()
            else:
                expected.append((["getenv", PRIMARY, "SIMULATOR_UDID"], identity_limit))
                self.launch_identity.assert_called_once()
                self.identity.stdout.close.assert_called_once_with()
                self.identity.wait.assert_called_once_with()
            self.assertEqual(self.calls, expected)
        log = self.log.getvalue()[start:]
        self.assertIn("Identity schedule: final window only", log)
        self.assertNotIn("Identity trigger: system app", log)
        self.assertNotIn("Status=", log)
        if error is not None:
            self.assertNotIn("iPhone ready", log)
        return log

    def test_prepared_phones_ignore_early_hints_and_wait_only_until_the_final_window(self):
        self.elapsed = {"bootstatus": 90, "getenv": 30}
        self.responses["bootstatus"] = (SYSTEM_APP, SYSTEM_APP)
        for phone, remaining in ((PRIMARY, 53), (SECONDARY, 57)):
            with self.subTest(primary=phone == PRIMARY):
                self.responses["getenv"] = phone.encode()
                log = self.check_prepared_startup(phone)
                self.assertEqual(self.sleeps, [remaining])
                self.assertIn("Identity trigger: final window, observer running: no", log)
                self.assertIn("iPhone ready in 180.000s", log)

    def test_prepared_phones_stop_immediately_on_failure_after_early_hint(self):
        self.elapsed = {"bootstatus": 70}
        for phone, stopped in ((PRIMARY, 1077), (SECONDARY, 1073)):
            with self.subTest(primary=phone == PRIMARY):
                self.exit_status = 0
                self.responses["bootstatus"] = (SYSTEM_APP, b"Data Migration Failed")
                self.check_prepared_startup(phone, error=ValueError, identity_limit=None)
                self.child.kill.assert_called_once()
                self.assertEqual(self.sleeps, [])
                self.assertEqual(self.now, stopped)
                self.responses["bootstatus"] = SYSTEM_APP
                self.exit_status = 1
                self.check_prepared_startup(phone, error=subprocess.CalledProcessError, identity_limit=None)
                self.assertEqual(self.sleeps, [])
                self.assertEqual(self.now, stopped)

    def test_prepared_phones_debit_late_wake_and_skip_expired_query(self):
        self.responses["bootstatus"] = SYSTEM_APP
        for phone in (PRIMARY, SECONDARY):
            with self.subTest(primary=phone == PRIMARY):
                self.responses["getenv"] = phone.encode()
                self.elapsed = {"bootstatus": 90, "oversleep": 4, "getenv": 26}
                log = self.check_prepared_startup(phone, identity_limit=26)
                self.assertIn("iPhone ready in 180.000s", log)
                self.elapsed["oversleep"] = 30
                self.check_prepared_startup(phone, error=subprocess.TimeoutExpired, identity_limit=None)

    def check_prepared_overlap(self, phone, *, identity, duration=5, tail=b"", error=None):
        hinted = Event()
        release = Event()
        self.elapsed = {"getenv": duration}

        def after_hint():
            hinted.set()
            self.assertTrue(release.wait(5))
            return tail

        def reach_window(signal, timeout):
            self.assertTrue(hinted.wait(5))
            self.assertEqual(timeout, 1150 - self.now)
            if signal.is_set():
                return True
            self.now += timeout
            return False

        def identify():
            self.assertTrue(self.observer.is_alive())
            completed = self.now
            release.set()
            self.assertEqual(completed, 1150 + duration)
            return identity

        self.responses["bootstatus"] = (SYSTEM_APP, SYSTEM_APP, after_hint)
        self.responses["getenv"] = identify
        with patch.object(StartupSignal, "wait", reach_window):
            log = self.check_prepared_startup(phone, error=error)
        self.assertEqual(self.sleeps, [])
        self.assertIn("Identity trigger: final window, observer running: yes", log)
        return log

    def test_prepared_phones_overlap_one_isolated_query_at_boundary_despite_live_hints(self):
        self.configure_runner_basics()
        for phone in (PRIMARY, SECONDARY):
            with self.subTest(primary=phone == PRIMARY):
                log = self.check_prepared_overlap(phone, identity=phone.encode(), duration=30)
                self.assertIn("iPhone ready in 180.000s", log)
                self.child.kill.assert_not_called()

    def test_prepared_phones_reject_migration_or_timeout_after_boundary_query(self):
        for phone in (PRIMARY, SECONDARY):
            with self.subTest(primary=phone == PRIMARY):
                log = self.check_prepared_overlap(phone, identity=phone.encode(), tail=b"Status=3,", error=ValueError)
                self.assertIn("iPhone migration failed", log)
                self.child.kill.assert_called_once()
                log = self.check_prepared_overlap(
                    phone, identity=phone.encode(), tail=None, error=subprocess.TimeoutExpired
                )
                self.assertIn("Last reported boot phase: system app", log)
                self.child.kill.assert_called_once()

    def test_prepared_phones_join_observer_on_wrong_or_late_identity(self):
        for phone, wrong in ((PRIMARY, SECONDARY), (SECONDARY, PRIMARY)):
            with self.subTest(primary=phone == PRIMARY):
                log = self.check_prepared_overlap(phone, identity=wrong.encode(), error=ValueError)
                self.assertIn("iPhone identity mismatch", log)
                self.child.wait.assert_called_once()
                log = self.check_prepared_overlap(
                    phone, identity=phone.encode(), duration=31, error=subprocess.TimeoutExpired
                )
                self.assertIn("Identity timeout: late success, expected identity observed", log)
                self.child.wait.assert_called_once()

    def test_prepared_phones_reject_expired_wait_and_clean_up_both_children(self):
        for phone in (PRIMARY, SECONDARY):
            with self.subTest(primary=phone == PRIMARY):
                expired = subprocess.TimeoutExpired("private output", 30, output=phone.encode())
                log = self.check_prepared_overlap(phone, identity=expired, duration=30, error=subprocess.TimeoutExpired)
                self.assertIn("Identity timeout: wait expired, expected identity observed", log)
                self.child.wait.assert_called_once()
                if phone == PRIMARY:
                    self.assert_identity_cleanup(killed=True)
                else:
                    self.assert_query_cleanup(killed=True)

    def test_cache_outcome_alone_does_not_change_self_hosted_scheduling(self):
        self.runner["IOS_RUNTIME_CACHE_OUTCOME"] = "success"
        with self.hosted_macos(), self.during_system_app():
            self.runner["RUNNER_ENVIRONMENT"] = "self-hosted"
            widths.boot_phone(PRIMARY, "Shutdown", primary=True)
        self.launch_help.assert_not_called()

    def test_prepared_warm_primary_still_queries_as_soon_as_ready(self):
        self.runner["IOS_RUNTIME_CACHE_OUTCOME"] = "success"
        self.elapsed = {"bootstatus": 8}
        with self.hosted_macos():
            widths.boot_phone(PRIMARY, "Booted", primary=True)
        self.launch_help.assert_not_called()
        self.assertEqual(self.sleeps, [])
        self.assertIn("Identity trigger: ready, observer running: no", self.log.getvalue())
        self.assertIn("iPhone ready in 8.000s", self.log.getvalue())

    def test_hosted_secondary_launch_debits_cap_even_before_final_window(self):
        self.configure_runner_basics()
        self.stage_system_app(identity=SECONDARY.encode(), duration=30)
        self.elapsed.update(launch=7, getenv=23)
        self.check_hosted_secondary(identity_limit=23)
        self.assert_query_cleanup(killed=False)
        self.assertIn("Identity trigger: system app, observer running: yes", self.log.getvalue())
        self.assertIn("iPhone ready in 105.000s", self.log.getvalue())

    def test_prepared_secondary_launch_debits_shorter_window_after_late_wake(self):
        self.configure_runner_basics()
        self.responses["getenv"] = SECONDARY.encode() + b"\r\n"
        self.elapsed = {"bootstatus": 111, "oversleep": 4, "launch": 3, "getenv": 23}
        log = self.check_prepared_startup(SECONDARY, identity_limit=23)
        self.assert_query_cleanup(killed=False)
        self.assertIn("Identity timing: launch 3.000s, wait 23.000s, cleanup 0.000s, child exited", log)
        self.assertIn("iPhone ready in 180.000s", log)

    def test_hosted_secondary_launch_exhaustion_reaps_without_reading_or_retrying(self):
        self.runner["IOS_RUNTIME_CACHE_OUTCOME"] = "success"
        for oversleep, launch, status in ((0, 30, None), (4, 26, 0), (4, 27, None)):
            with self.subTest(oversleep=oversleep, launch=launch, status=status):
                def create(command):
                    process = self.create_identity(command)
                    process.returncode = status
                    return process

                self.launch_secondary_identity.side_effect = create
                self.elapsed = {"boot": 3, "bootstatus": 111, "oversleep": oversleep, "launch": launch, "cleanup": 2}
                start = self.log.tell()
                self.check_hosted_secondary(error=widths.IdentityLaunchExpired, identity_limit=None, launch_only=True)
                self.identity.stdout.read.assert_not_called()
                self.assert_query_cleanup(killed=status is None)
                log = self.log.getvalue()[start:]
                self.assertIn(f"launch {launch:.3f}s, wait 0.000s, cleanup 2.000s", log)
                self.assertIn("Identity timeout: launch exhausted, no stdout observed", log)

    def test_hosted_secondary_launch_failure_never_waits_or_retries(self):
        self.elapsed = {"boot": 2}
        self.launch_secondary_identity.side_effect = OSError("private output")
        self.check_hosted_secondary(error=OSError, identity_limit=None, launch_only=True)
        self.identity.wait.assert_not_called()
        self.assertIn("child unavailable", self.log.getvalue())

    def test_prepared_secondary_timeout_reaps_live_or_exited_child_without_log_query(self):
        self.elapsed = {"bootstatus": 111, "oversleep": 4, "launch": 3, "getenv": 23, "cleanup": 2}
        for status, state in ((None, "running"), (0, "exited")):
            with self.subTest(state=state):
                def expire():
                    self.identity.returncode = status
                    return subprocess.TimeoutExpired("private output", 23, output=SECONDARY.encode())

                self.responses["getenv"] = expire
                log = self.check_prepared_startup(SECONDARY, error=subprocess.TimeoutExpired, identity_limit=23)
                self.assert_query_cleanup(killed=status is None)
                self.assertIn(f"launch 3.000s, wait 23.000s, cleanup 2.000s, child {state}", log)
                self.assertIn("Identity timeout: wait expired, expected identity observed", log)

    def test_prepared_secondary_late_exact_output_or_cleanup_prevents_fixture(self):
        self.responses["getenv"] = SECONDARY.encode()
        for wait, cleanup in ((24, 0), (23, 1)):
            with self.subTest(wait=wait, cleanup=cleanup):
                self.elapsed = {"bootstatus": 111, "oversleep": 4, "launch": 3, "getenv": wait, "cleanup": cleanup}
                log = self.check_prepared_startup(SECONDARY, error=subprocess.TimeoutExpired, identity_limit=23)
                self.assert_query_cleanup(killed=False)
                self.assertIn(f"launch 3.000s, wait {wait:.3f}s, cleanup {cleanup:.3f}s, child exited", log)
                self.assertIn("Identity timeout: late success, expected identity observed", log)

    def test_prepared_secondary_requires_zero_exit_and_exact_target_before_fixture(self):
        failed = subprocess.CalledProcessError(1, "private output", output=SECONDARY.encode())
        for response, error in (
            (failed, subprocess.CalledProcessError),
            (None, ValueError),
            (b"", ValueError),
            (PRIMARY.encode(), ValueError),
            (SECONDARY.encode() + b"\n\n", ValueError),
            (SECONDARY.encode() + b"\nprivate output", ValueError),
        ):
            with self.subTest(error=error):
                self.responses["getenv"] = response
                self.check_prepared_startup(SECONDARY, error=error)
                self.assert_query_cleanup(killed=False)

    def test_hosted_secondary_wait_or_pipe_error_still_reaps_before_failure(self):
        self.elapsed = {"boot": 2}
        self.responses["getenv"] = OSError("private output")
        self.check_hosted_secondary(error=OSError)
        self.assert_query_cleanup(killed=True)
        self.responses["getenv"] = SECONDARY.encode()
        self.identity.stdout.close.side_effect = OSError("private output")
        self.check_hosted_secondary(error=OSError)
        self.assert_query_cleanup(killed=False)

    def test_hosted_secondary_migration_during_identity_launch_blocks_fixture(self):
        release = Event()
        stopped = Event()
        self.elapsed = {"boot": 2, "launch": 3}

        def fail_migration():
            self.assertTrue(release.wait(5))
            return b"Data Migration Failed"

        def launch(command):
            self.child.__exit__.side_effect = lambda *_: stopped.set()
            release.set()
            self.assertTrue(stopped.wait(5))
            return self.create_identity(command)

        self.responses.update(bootstatus=(SYSTEM_APP, fail_migration), getenv=SECONDARY.encode())
        self.launch_secondary_identity.side_effect = launch
        self.check_hosted_secondary(error=ValueError, identity_limit=27)
        self.child.kill.assert_called_once()
        self.assert_query_cleanup(killed=False)
        self.assertIn("iPhone migration failed", self.log.getvalue())

    def test_hosted_secondary_early_readiness_waits_for_its_own_final_window(self):
        self.configure_runner_basics()
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"shutdown": 40, "boot": 2, "bootstatus": 90, "getenv": 30}
        self.check_hosted_secondary()
        self.assertEqual(self.sleeps, [58])
        self.assertIn("Identity trigger: final window, observer running: no", self.log.getvalue())
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_hosted_secondary_late_wake_shortens_or_exhausts_identity_window(self):
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"boot": 2, "bootstatus": 90, "oversleep": 4, "getenv": 27}
        self.check_hosted_secondary(error=subprocess.TimeoutExpired, identity_limit=26)
        self.assertIn("Identity timeout: late success, expected identity observed", self.log.getvalue())
        self.elapsed["oversleep"] = 30
        self.check_hosted_secondary(error=subprocess.TimeoutExpired, identity_limit=None)

    def test_hosted_secondary_overlaps_live_observer_in_final_window(self):
        with self.observe_until_window(identity=SECONDARY.encode()):
            self.check_hosted_secondary()
        self.assertEqual(self.sleeps, [])
        self.assertIn("Identity trigger: final window, observer running: yes", self.log.getvalue())
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_hosted_secondary_overlaps_one_isolated_query_on_complete_signal(self):
        self.configure_runner_basics()
        self.stage_system_app(identity=SECONDARY.encode())
        self.check_hosted_secondary()
        self.child.kill.assert_not_called()
        self.assertEqual(self.sleeps, [])
        self.assertIn("Identity trigger: system app, observer running: yes", self.log.getvalue())
        self.assertIn("iPhone ready in 80.000s", self.log.getvalue())

    def test_hosted_secondary_observer_failure_or_expiry_prevents_identity(self):
        self.elapsed = {"boot": 2}
        self.responses["bootstatus"] = (b"Status=3, isTerminal=YES\n" + SYSTEM_APP,)
        self.check_hosted_secondary(error=ValueError, identity_limit=None)
        self.child.kill.assert_called_once()
        self.responses["bootstatus"] = (b"private output",)
        self.exit_status = 1
        self.check_hosted_secondary(error=subprocess.CalledProcessError, identity_limit=None)
        self.exit_status = 0
        self.elapsed["bootstatus"] = 179
        self.check_hosted_secondary(error=subprocess.TimeoutExpired, identity_limit=None)
        self.assertEqual(self.sleeps, [])

    def test_hosted_secondary_signal_cannot_override_exit_or_expired_budget(self):
        def buffered_signal():
            self.child.poll.return_value = 1
            return SYSTEM_APP

        self.elapsed = {"boot": 2}
        self.responses["bootstatus"] = (buffered_signal,)
        self.exit_status = 1
        self.check_hosted_secondary(error=subprocess.CalledProcessError, identity_limit=None)
        self.exit_status = 0
        self.responses["bootstatus"] = SYSTEM_APP
        self.elapsed["bootstatus"] = 178
        self.check_hosted_secondary(error=subprocess.TimeoutExpired, identity_limit=None)
        self.assertEqual(self.sleeps, [])

    def test_hosted_secondary_migration_after_signal_stops_before_fixture(self):
        self.stage_system_app(identity=SECONDARY.encode(), tail=b"Data Migration Failed")
        self.check_hosted_secondary(error=ValueError)
        self.child.kill.assert_called_once()
        self.assertIn("iPhone migration failed", self.log.getvalue())

    def test_hosted_secondary_joins_failed_observer_after_exact_identity(self):
        with self.observe_until_window(identity=SECONDARY.encode(), status=(None,), duration=0):
            self.check_hosted_secondary(error=subprocess.TimeoutExpired)
        self.child.kill.assert_called_once()
        self.assertIn("Last reported boot phase: unavailable", self.log.getvalue())

    def test_hosted_secondary_failed_or_late_identity_still_joins_observer(self):
        expired = subprocess.TimeoutExpired("private output", 30, output=SECONDARY.encode())
        failed = subprocess.CalledProcessError(1, "private output", output=SECONDARY.encode())
        for response, duration, error in (
            (PRIMARY.encode(), 5, ValueError),
            (failed, 5, subprocess.CalledProcessError),
            (expired, 30, subprocess.TimeoutExpired),
            (SECONDARY.encode(), 31, subprocess.TimeoutExpired),
        ):
            with self.subTest(error=error, duration=duration):
                self.stage_system_app(identity=response, duration=duration)
                self.check_hosted_secondary(error=error)
                self.child.wait.assert_called_once()
                self.child.kill.assert_not_called()
        self.assertIn("Identity timeout: late success, expected identity observed", self.log.getvalue())

    def test_secondary_keeps_identity_first_when_warm_or_self_hosted(self):
        self.responses["getenv"] = SECONDARY.encode()
        with self.hosted_macos():
            widths.boot_phone(SECONDARY, "Booted", primary=False)
            self.runner["RUNNER_ENVIRONMENT"] = "self-hosted"
            widths.boot_phone(SECONDARY, "Shutdown", primary=False)
        self.assertEqual(self.calls, [
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 180),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 180),
        ])
        self.assertEqual(self.sleeps, [])
        self.lookup.assert_not_called()
        self.launch_help.assert_not_called()
        self.launch_secondary_identity.assert_not_called()

    def test_secondary_gets_its_own_budget_after_shutdown_and_recheck(self):
        self.responses["list"] = [self.devices("Booted"), self.devices("Shutdown")]
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"shutdown": 40, "boot": 130, "getenv": 20, "bootstatus": 25}
        with patch.object(widths, "start_secondary_fixture") as fixture:
            widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_called_once_with(SECONDARY)
        self.assertEqual(self.calls, [
            (["list", "devices", "available", "-j"], 30),
            (["shutdown", PRIMARY], 60),
            (["list", "devices", "available", "-j"], 30),
            (["boot", SECONDARY], 180),
            (["getenv", SECONDARY, "SIMULATOR_UDID"], 30),
            (["bootstatus", SECONDARY], 30),
        ])

    def test_secondary_late_success_never_starts_fixture(self):
        self.responses["list"] = self.devices("Shutdown")
        self.responses["getenv"] = SECONDARY.encode()
        self.elapsed = {"boot": 155, "getenv": 20, "bootstatus": 6}
        with patch.object(widths, "start_secondary_fixture") as fixture:
            with self.assertRaises(subprocess.TimeoutExpired):
                widths.prepare_secondary(PRIMARY, SECONDARY)
            fixture.assert_not_called()


class TwoPhoneReportTests(unittest.TestCase):
    method = "testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge"
    case = f"iOSFilterBarEdgeTests/{method}()"

    def results(self, cases, failed=None):
        tests = []
        for name in sorted(cases):
            result = "Failed" if name == failed else "Passed"
            tests.append({"nodeType": "Test Case", "nodeIdentifier": name, "result": result})
        bundles = [{"nodeType": "UI test bundle", "name": widths.UI, "children": tests}]
        if self.case in cases:
            for name in ("RealCoffeeiOSTests", "RealCoffeeiOSAutoFillTests"):
                unit = {"nodeType": "Test Case", "result": "Passed"}
                bundles.append({"nodeType": "Unit test bundle", "name": name, "children": [unit]})
        return json.dumps({"testNodes": bundles}).encode()

    def two_phones(self, output, primary, secondary, *, failed=True):
        cases = widths.REQUIRED | {self.case}
        runner = {"PRIMARY": PRIMARY, "SECONDARY": SECONDARY, "SECOND_WIDTH": "true"}
        builds = [
            subprocess.CompletedProcess([], primary, stdout=output),
            subprocess.CompletedProcess([], secondary, stdout=b"private output"),
        ]
        results = [self.results(cases, self.case if failed else None), self.results(widths.REQUIRED)]
        activities = [b"Generator width 402 pt"] * 3 + [b"Generator width 440 pt"] * 3
        log = io.StringIO()
        with ExitStack() as stack:
            stack.enter_context(redirect_stdout(log))
            stack.enter_context(redirect_stderr(log))
            stack.enter_context(patch.object(widths, "os", SimpleNamespace(environ=runner)))
            stack.enter_context(patch.object(widths, "expected_cases", return_value=cases))
            stack.enter_context(patch.object(widths, "prepare_secondary"))
            stack.enter_context(patch.object(widths.subprocess, "run", side_effect=builds))
            stack.enter_context(patch.object(widths.subprocess, "check_output", side_effect=results))
            stack.enter_context(patch.object(widths, "test_activities", side_effect=activities))
            status = widths.main()
        self.assertEqual(status, primary or secondary)
        for value in ("private output", PRIMARY, SECONDARY):
            self.assertNotIn(value, log.getvalue())
        lines = log.getvalue().splitlines()
        self.assertIn(f"xcodebuild exit {primary}", lines)
        self.assertIn(f"xcodebuild exit {secondary}", lines)
        self.assertIn("Generator width 402 pt", lines)
        self.assertIn("Generator width 440 pt", lines)
        return [line for line in lines if line.startswith("Filter diagnostic")]

    def test_filter_failure_reports_only_matching_line_numbers_and_keeps_both_failures(self):
        target = f"-[RealCoffeeiOSUITests.iOSFilterBarEdgeTests {self.method}]"
        output = (
            f"/private output/iOSFilterBarEdgeTests.swift:52:4: error: {target} : {PRIMARY}\n"
            f"iOSFilterBarEdgeTests.swift:28: error: iOSFilterBarEdgeTests.{self.method}() : private output\n"
            f"iOSFilterBarEdgeTests.swift:22: error: {target} : private output\n"
            f"iOSFilterBarEdgeTests.swift:22: error: {target} : private output\n"
            f"iOSFilterBarEdgeTests.swift:23: error: {target.replace(self.method, 'testOther')} : private output\n"
        )
        self.assertEqual(self.two_phones(output.encode(), 65, 74), [
            "Filter diagnostic at iOSFilterBarEdgeTests.swift:22",
            "Filter diagnostic at iOSFilterBarEdgeTests.swift:28",
            "Filter diagnostic at iOSFilterBarEdgeTests.swift:52",
        ])

    def test_filter_failure_without_matching_error_reports_unavailable(self):
        target = f"-[RealCoffeeiOSUITests.iOSFilterBarEdgeTests {self.method}]"
        output = (
            f"OtheriOSFilterBarEdgeTests.swift:21: error: {target} : private output\n"
            f"iOSFilterBarEdgeTests.swift:22: warning: {target} : private output\n"
            f"iOSFilterBarEdgeTests.swift:123456: error: {target} : private output\n"
            f"iOSFilterBarEdgeTests.swift:24: error: private output {target}\n"
            f"Other.swift:25: error: {target} : private output\n"
        )
        for data in (b"", output.encode() + b"\xffprivate output"):
            with self.subTest(empty=not data):
                self.assertEqual(self.two_phones(data, 65, 0), ["Filter diagnostic unavailable"])

    def test_passing_filter_never_claims_an_error_or_masks_secondary_exit(self):
        output = f"iOSFilterBarEdgeTests.swift:22: error: -[iOSFilterBarEdgeTests {self.method}] : private output"
        for status in (0, 74):
            with self.subTest(secondary=status):
                self.assertEqual(self.two_phones(output.encode(), 0, status, failed=False), [])
