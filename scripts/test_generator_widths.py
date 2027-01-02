import io
import json
import os
import plistlib
import subprocess
import tempfile
import textwrap
import unittest
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from pathlib import Path
from types import MappingProxyType, SimpleNamespace
from unittest.mock import MagicMock, call, patch

import generator_widths as widths


PRIMARY = "11111111-1111-1111-1111-111111111111"
SECONDARY = "22222222-2222-2222-2222-222222222222"
RUNNER_TEMP = "/private output/job"
COMPILER_SETTINGS = [
    "COMPILATION_CACHE_ENABLE_CACHING=YES",
    f"COMPILATION_CACHE_CAS_PATH={RUNNER_TEMP}/RealCoffeeCompilationCache.noindex",
    f"MODULE_CACHE_DIR={RUNNER_TEMP}/RealCoffeeModuleCache.noindex",
    "COMPILER_INDEX_STORE_ENABLE=NO",
]
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
HEADER = b"Monitoring boot status for iPhone 17 (" + PRIMARY.encode() + b").\r\n"
OTHER_HEADER = b"Monitoring boot status for iPhone 17 Pro Max (" + SECONDARY.encode() + b").\r\n"
SYSTEM_APP = b"Status=4, isTerminal=NO, Elapsed=01:13.\n"
FINISHED = b"[2026-12-01 00:01:18 +0000] Status=4294967295, isTerminal=YES, Elapsed=01:18.\r\n    Finished\r\n"
BOOTED = b"Device already booted, nothing to do.\n"
BOOTING = b"Booting device...\r\n"


def phone(model, udid, state):
    return {
        "name": model,
        "udid": udid,
        "state": state,
        "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType." + model.replace(" ", "-"),
        "isAvailable": True,
    }


def inventory(primary_state="Shutdown", secondary_state="Shutdown"):
    phones = [phone("iPhone 17", PRIMARY, primary_state), phone("iPhone 17 Pro Max", SECONDARY, secondary_state)]
    models = [{"name": item["name"], "identifier": item["deviceTypeIdentifier"]} for item in phones]
    runtime = {
        "identifier": RUNTIME, "name": "iOS 26.5", "version": "26.5",
        "isAvailable": True, "supportedDeviceTypes": models,
    }
    return {"runtimes": [runtime], "devices": {RUNTIME: phones}}


class CaseDiscoveryTests(unittest.TestCase):
    def test_class_members_and_nested_types_preserve_the_enclosing_suite(self):
        source = MagicMock()
        source.read_text.return_value = """@MainActor final class iOSGeneratorStableLayoutTests: XCTestCase {
    override class func setUp() {}
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() throws {}
    class var enabled: Bool { true }
    func testPassphraseControlsStayPutAcrossRegenerations() {}
    func testOutputAndActionsStayPinnedAboveOptions() {}
    private final class Helper {}
    @MainActor func testSliderPositionHoldsWhileTheSliderIsDragged() {}
}
public class AdditionalTests: XCTestCase {
    func testAdditional() {}
}
private extension iOSGeneratorStableLayoutTests {
    class func prepare() {}
    func testExtended() {}
}
extension AdditionalTests {
    func testFuture() async throws {}
}
"""
        with patch.object(Path, "rglob", return_value=[source]):
            self.assertEqual(widths.expected_cases(), widths.REQUIRED | {
                "AdditionalTests/testAdditional()",
                "iOSGeneratorStableLayoutTests/testExtended()",
                "AdditionalTests/testFuture()",
            })

    def test_checked_out_ui_sources_include_the_required_scenarios(self):
        cases = widths.expected_cases()
        generators = {
            "iOSGeneratorStableLayoutTests/testLengthSectionStaysPutFromTheShortestToTheLongestPassword()",
            "iOSGeneratorStableLayoutTests/testPassphraseControlsStayPutAcrossRegenerations()",
            "iOSGeneratorStableLayoutTests/testSliderPositionHoldsWhileTheSliderIsDragged()",
            "iOSGeneratorStableLayoutTests/testOutputAndActionsStayPinnedAboveOptions()",
        }
        self.assertEqual(widths.REQUIRED, generators)
        self.assertLessEqual(generators, cases)
        self.assertLessEqual({
            "iOSFilterBarEdgeTests/testFirstChipRestsInsetFromTheListCardLikeBefore()",
            "iOSFilterBarEdgeTests/testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge()",
        }, cases)
        selected = {
            "testEnvironmentsAndNotesOpenTheSameMaskedItemAndKeepTheSelectedChipVisible",
            "testSelectedLastChipStaysOnScreenAfterOpeningAnItemAndGoingBack",
            "testReturningFromAnItemRevealsTheManuallyScrolledAwayLastChip",
            "testSelectingAChipScrollsItFullyIntoView",
            "testSelectedLastChipStaysOnScreenAfterLeavingTheVaultTabAndComingBack",
            "testSelectionChangedByCreatingAFolderBringsTheFirstChipBackIntoView",
            "testSelectedChipStaysOnScreenAfterScrollingTheListFarEnoughToReleaseTheBarAndBack",
            "testSelectedChipStaysOnScreenAfterOpeningAnItemFromTheScrolledListAndGoingBack",
            "testSelectedChipStaysOnScreenAfterTabSwitchWhileTheListIsScrolled",
        }
        self.assertLessEqual({f"iOSSelectedChipVisibleTests/{name}()" for name in selected}, cases)
        details = {
            "testTappingAUsernameRowCopiesItAndShowsTheBanner",
            "testTappingTheEyeRevealsThePasswordWithoutCopying",
            "testEditToolbarButtonOpensTheEditor",
            "testToolbarShowsTwoIconsForFavoriteOffAndOn",
            "testCardNumberIsGroupedAndBrandIsABadgeOnTheNumberRow",
            "testCardWithoutANumberShowsItsBrandRow",
            "testTappingTheNumberRowShowsTheCopiedBanner",
            "testLoginSummaryShowsOneNameAndTypeWithoutDetails",
            "testCardSummaryShowsOneNameAndTypeWithoutDetails",
            "testSecureNoteSummaryShowsOneNameAndTypeWithoutDetails",
            "testLoginWithDatesShowsUpdatedAndCreatedFootnote",
            "testCardWithoutDatesShowsNoFootnote",
            "testPopulatedAndMinimalLoginsKeepTheSameHeadingAndInitialFields",
            "testLongHeadingAndNotesScrollWithoutEmptySignInOrWebsiteRows",
            "testPasswordTapAndLongPressKeepTheValueMaskedOutsideLargeType",
            "testGatedDetailAllowsTrashCancellationWithoutEditAndClearsRevealsOnLeaving",
            "testMoreConfirmsTrashAndSeparatesRestoreFromPermanentDeletion",
        }
        self.assertLessEqual({f"iOSItemDetailTapTests/{name}()" for name in details}, cases)
        self.assertLessEqual({
            "iOSEnvironmentNoteUITests/testProtectedConfigurationHidesVariablesSourceAndActionsBeforeVerification()",
            "iOSWatchtowerSummaryTests/testReadOnlySummaryKeepsZeroValuesWithTheirLabels()",
            "iOSWatchtowerSummaryTests/testPopulatedSummaryPairsAllSixAccessibleValuesWithTheirLabels()",
            "iOSWatchtowerSummaryTests/testGroupedFindingsOpenTheirOwnDetailsAndKeepReprompt()",
        }, cases)


class SimulatorStartupTests(unittest.TestCase):
    def setUp(self):
        self.now = 1000
        self.calls = []
        self.monitor = ["bootstatus", PRIMARY, "-b"]
        self.sleeps = []
        self.elapsed = {}
        self.responses = {}
        self.chunks = iter(())
        self.limits = []
        self.log = io.StringIO()
        self.errors = io.StringIO()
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
        self.openpty = MagicMock(return_value=(8, 9))
        self.close = MagicMock(side_effect=self.close_descriptor)
        self.read = MagicMock(side_effect=self.read_chunk)
        host = SimpleNamespace(
            environ=self.parent, access=os.access, X_OK=os.X_OK,
            openpty=self.openpty, read=self.read, close=self.close,
        )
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
        stack.enter_context(redirect_stderr(self.errors))
        self.exit_status = 0
        self.child = MagicMock()
        self.child.returncode = None
        self.child.poll.side_effect = lambda: self.child.returncode
        self.child.wait.side_effect = self.wait
        self.launch = stack.enter_context(patch.object(widths.subprocess, "Popen", side_effect=self.start_process))
        self.select = stack.enter_context(patch.object(widths, "select", side_effect=self.readable))
        self.build = stack.enter_context(patch.object(widths, "build_secondary"))
        self.fixture = stack.enter_context(patch.object(widths, "start_secondary_fixture"))

    def tearDown(self):
        self.assertIs(widths.os.environ, self.parent)
        self.assertEqual(self.errors.getvalue(), "")
        for value in (PRIMARY, SECONDARY, "private output", str(self.root), "Status=", "Monitoring boot status"):
            self.assertNotIn(value, self.log.getvalue())
        self.assertEqual(self.sleeps, [])

    def stream(self, *chunks):
        self.chunks = iter(chunks)

    def after(self, seconds, chunk):
        def delayed():
            self.now += seconds
            return chunk
        return delayed

    def start_process(self, command, *, stdout, stderr, stdin, bufsize, env):
        self.assertIs(widths.os.environ, self.parent)
        self.assertEqual(env, self.expected_env)
        self.assertEqual(command, [str(self.tool), *self.monitor])
        self.assertEqual((stdin, stdout, stderr, bufsize), (subprocess.DEVNULL, 9, subprocess.STDOUT, 0))
        self.calls.append(command[1:])
        self.now += self.elapsed.get("launch", 0)
        return self.child

    def wait(self, timeout=None):
        if timeout is None:
            self.assertTrue(self.child.kill.called or self.child.returncode is not None)
            self.now += self.elapsed.get("reap", 0)
            return self.child.returncode
        self.assertGreaterEqual(timeout, 0)
        self.now += self.elapsed.get("wait", 0)
        if isinstance(self.exit_status, Exception):
            raise self.exit_status
        self.child.returncode = self.exit_status
        return self.exit_status

    def close_descriptor(self, descriptor):
        if descriptor == 8:
            self.now += self.elapsed.get("cleanup", 0)

    def readable(self, readers, writers, errors, timeout):
        self.assertEqual((readers, writers, errors), ([8], [], []))
        self.assertGreaterEqual(timeout, 0)
        self.assertEqual(self.close.call_args_list[-1], call(9))
        self.limits.append(timeout)
        self.chunk = next(self.chunks, b"")
        if self.chunk is None:
            self.now += timeout
            return [], [], []
        return readers, [], []

    def read_chunk(self, descriptor, size):
        self.assertEqual(descriptor, 8)
        self.assertGreater(size, 0)
        if isinstance(self.chunk, Exception):
            raise self.chunk
        if callable(self.chunk):
            return self.chunk()
        return self.chunk

    def sleep(self, seconds):
        self.sleeps.append(seconds)

    def simulate(self, command, *, check, stdout, stderr, timeout, **kwargs):
        self.assertIs(widths.os.environ, self.parent)
        self.assertEqual(command[:2], ["xcrun", "simctl"])
        self.assertTrue(check)
        self.assertEqual(stderr, subprocess.DEVNULL)
        stage = command[2]
        self.assertEqual(stdout, subprocess.PIPE if stage == "list" else subprocess.DEVNULL)
        self.calls.append(command[2:])
        self.assertIn(stage, ("list", "shutdown"))
        self.assertEqual(timeout, {"list": 30, "shutdown": 60}[stage])
        self.now += self.elapsed.get(stage, 0)
        response = self.responses.get(stage)
        if isinstance(response, list):
            response = response.pop(0)
        if isinstance(response, Exception):
            raise response
        return subprocess.CompletedProcess(command, 0, stdout=response)

    def assert_closed(self, *, killed):
        self.launch.assert_called_once()
        self.assertEqual(self.close.call_args_list, [call(9), call(8)])
        if killed:
            self.child.kill.assert_called_once_with()
        else:
            self.child.kill.assert_not_called()
        self.child.poll.assert_called_once_with()
        self.child.wait.assert_called_with()
        self.assertEqual(self.child.wait.call_args_list.count(call()), 1)

    def primary(self, state="Shutdown"):
        self.monitor = ["bootstatus", PRIMARY, "-b"] if state == "Shutdown" else ["bootstatus", PRIMARY]
        widths.boot_phone(PRIMARY, state, primary=True)

    def reject(self, *chunks, error=ValueError, state="Shutdown"):
        self.stream(*chunks)
        with self.assertRaises(error) as caught:
            self.primary(state)
        self.assertNotIn("iPhone ready", self.log.getvalue())
        return caught.exception

    def secondary(self, *chunks, error=None):
        self.monitor = ["bootstatus", SECONDARY, "-b"]
        self.stream(*chunks)
        if "list" not in self.responses:
            self.responses["list"] = [json.dumps(inventory("Booted")), json.dumps(inventory())]
        if error is None:
            widths.prepare_secondary(PRIMARY, SECONDARY, self.root)
            self.build.assert_called_once_with(SECONDARY, self.root)
            self.fixture.assert_called_once_with(SECONDARY, self.root)
        else:
            with self.assertRaises(error):
                widths.prepare_secondary(PRIMARY, SECONDARY, self.root)
            self.build.assert_not_called()
            self.fixture.assert_not_called()
            self.assertNotIn("iPhone ready", self.log.getvalue())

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

    def test_primary_child_uses_resolved_xcode_and_only_runner_basics(self):
        self.configure_runner_basics()
        self.stream(HEADER, SYSTEM_APP, FINISHED)
        self.primary()
        self.lookup.assert_called_once_with(
            ["xcrun", "--find", "simctl"], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30
        )
        self.assert_closed(killed=False)

    def test_isolated_timeout_keeps_parent_environment_and_reaps_the_only_monitor(self):
        self.configure_runner_basics()
        self.reject(None, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)
        self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])

    def test_unexpected_state_or_invalid_target_stops_before_any_command(self):
        for target, state in [(PRIMARY, "private output"), (PRIMARY, None), ("booted", "Shutdown"), (None, "Booted")]:
            with self.subTest(state=state), self.assertRaises(ValueError):
                widths.boot_phone(target, state, primary=True)
        self.lookup.assert_not_called()
        self.assertEqual(self.calls, [])

    def test_shutdown_primary_boots_once_and_spends_one_budget(self):
        self.elapsed = {"launch": 5}
        self.stream(self.after(10, HEADER + BOOTING), self.after(150, SYSTEM_APP), self.after(12, FINISHED))
        self.primary()
        self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])
        self.assertEqual(self.limits, [25, 165, 15, 3])
        self.assertIn("Verified boot identity in 15.000s", self.log.getvalue())
        self.assertNotIn("simctl boot completed", self.log.getvalue())
        self.assertIn("simctl bootstatus completed", self.log.getvalue())
        self.assertIn("iPhone ready in 177.000s", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_booted_primary_checks_identity_and_readiness_without_booting(self):
        self.stream(HEADER, self.after(8, BOOTED))
        self.primary("Booted")
        self.assertEqual(self.calls, [["bootstatus", PRIMARY]])
        self.assertIn("iPhone ready in 8.000s", self.log.getvalue())

    def test_fast_cold_boot_finishes_without_padding_or_identity_probe(self):
        self.elapsed = {"launch": 2}
        self.stream(HEADER + BOOTED)
        self.primary()
        self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])
        self.assertEqual(self.now, 1002)
        self.assert_closed(killed=False)

    def test_active_primary_still_waits_for_terminal_status_when_boot_is_in_progress(self):
        self.stream(HEADER, SYSTEM_APP, self.after(80, FINISHED))
        self.primary("Booted")
        self.assertEqual(self.now, 1080)
        self.assertEqual(self.calls, [["bootstatus", PRIMARY]])

    def test_selected_tool_lookup_consumes_shared_budget(self):
        def resolve(*args, **kwargs):
            self.assertEqual(self.calls, [])
            self.now += 2
            return self.lookup.return_value

        self.lookup.side_effect = resolve
        self.stream(HEADER, FINISHED)
        self.primary("Booted")
        self.assertEqual(self.limits, [30, 178, 178])
        self.assertIn("iPhone ready in 2.000s", self.log.getvalue())

    def test_late_selected_tool_lookup_never_starts_the_phone(self):
        def resolve(*args, **kwargs):
            self.now += 31
            return self.lookup.return_value

        self.lookup.side_effect = resolve
        with self.assertRaises(subprocess.TimeoutExpired):
            self.primary()
        self.assertEqual(self.calls, [])
        self.openpty.assert_not_called()

    def test_cold_boot_failure_stops_the_only_monitor_without_retry(self):
        for chunk, error, killed in (
            (OSError("private output"), OSError, True),
            (b"", subprocess.CalledProcessError, False),
            (None, subprocess.TimeoutExpired, True),
        ):
            with self.subTest(error=error):
                self.calls.clear()
                self.launch.reset_mock()
                self.child.reset_mock()
                self.close.reset_mock()
                self.child.returncode = None
                self.exit_status = 1
                self.reject(HEADER, BOOTING, chunk, error=error)
                self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])
                self.assert_closed(killed=killed)

    def test_exhausted_or_late_terminal_setup_never_starts_cold_boot(self):
        for elapsed in (30, 31, 180, 181):
            with self.subTest(elapsed=elapsed):
                self.openpty.side_effect = self.after(elapsed, (8, 9))
                self.close.reset_mock()
                self.reject(error=subprocess.TimeoutExpired)
                self.assertEqual(self.calls, [])
                self.launch.assert_not_called()
                self.assertEqual(self.close.call_args_list, [call(9), call(8)])

    def test_booting_notice_is_not_a_monitor_header(self):
        self.reject(BOOTING, FINISHED)
        self.assertIn("Malformed boot header", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_booting_notice_without_terminal_success_fails_even_on_zero_exit(self):
        self.reject(HEADER + BOOTING)
        self.assertIn("Missing terminal boot status", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_primary_launch_debits_the_identity_cap(self):
        self.elapsed["launch"] = 7
        self.stream(self.after(23, HEADER), FINISHED)
        self.primary("Booted")
        self.assertEqual(self.limits, [23, 150, 150])
        self.assertIn("iPhone ready in 30.000s", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_cold_launch_and_progress_debit_the_shared_deadline(self):
        self.elapsed = {"launch": 3}
        self.stream(self.after(6, HEADER), self.after(170, SYSTEM_APP), self.after(1, FINISHED))
        self.primary()
        self.assertEqual(self.limits, [27, 171, 1, 0])
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_terminal_allocation_also_debits_the_identity_cap(self):
        def allocate():
            self.now += 6
            return 8, 9

        self.openpty.side_effect = allocate
        self.stream(HEADER + FINISHED)
        self.primary()
        self.assertEqual(self.limits, [24, 174])

    def test_primary_launch_exhaustion_never_waits_for_output(self):
        self.elapsed = {"launch": 30, "cleanup": 2}
        self.reject(HEADER + FINISHED, error=subprocess.TimeoutExpired)
        self.select.assert_not_called()
        self.read.assert_not_called()
        self.assert_closed(killed=True)
        self.assertEqual(self.now, 1032)

    def test_launch_exhaustion_discards_even_an_exited_child_without_reading(self):
        self.child.returncode = 0
        self.elapsed = {"launch": 181}
        self.reject(HEADER, FINISHED, error=subprocess.TimeoutExpired)
        self.read.assert_not_called()
        self.assert_closed(killed=False)

    def test_heading_split_within_budget_commits_only_on_newline(self):
        self.stream(HEADER[:10], self.after(13, HEADER[10:-1]), self.after(17, b"\n"), SYSTEM_APP, FINISHED)
        self.primary()
        self.assertEqual(self.limits, [30, 30, 17, 150, 150, 150])
        self.assert_closed(killed=False)

    def test_heading_with_unix_line_endings_and_fragmented_repeated_progress(self):
        self.stream(HEADER.replace(b"\r\n", b"\n"), b"[2026-12-01 00:01:13 +0000] Stat",
                    SYSTEM_APP[4:-1] + b"\r", b"\n", SYSTEM_APP, FINISHED)
        self.primary()
        self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])
        self.assert_closed(killed=False)

    def test_identity_requires_complete_header_even_if_exit_is_successful(self):
        self.reject(HEADER[:-1])
        self.assert_closed(killed=False)

    def test_identity_rejects_late_line_delimiter(self):
        self.reject(HEADER[:-1], self.after(30.001, b"\n" + FINISHED), error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)

    def test_identity_wait_has_no_sliding_timeout(self):
        self.reject(self.after(16, HEADER[:6]), self.after(13, HEADER[6:]), None, error=subprocess.TimeoutExpired)
        self.assertEqual(self.limits, [30, 14, 151])
        self.assertEqual(self.now, 1180)

    def test_missing_header_cannot_be_replaced_by_terminal_status(self):
        self.reject(FINISHED)
        self.assert_closed(killed=True)

    def test_empty_stream_and_zero_exit_are_not_readiness(self):
        self.reject()
        self.assert_closed(killed=False)

    def test_echoed_command_does_not_supply_identity(self):
        self.reject(b"xcrun simctl bootstatus " + PRIMARY.encode() + b"\n", FINISHED)
        self.assertIn("Malformed boot header", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_pasted_header_in_unrelated_text_is_not_accepted(self):
        self.reject(b"private output " + HEADER, FINISHED)
        self.read.assert_called_once()

    def test_header_requires_the_selected_model(self):
        self.reject(OTHER_HEADER.replace(SECONDARY.encode(), PRIMARY.encode()), FINISHED)
        self.assertIn("Boot model mismatch", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_header_requires_the_selected_identifier_even_for_warm_boot(self):
        self.reject(HEADER.replace(PRIMARY.encode(), SECONDARY.encode()), BOOTED, state="Booted")
        self.assertIn("Boot device ID mismatch", self.log.getvalue())
        self.assertEqual(self.calls, [["bootstatus", PRIMARY]])

    def test_heading_rejects_extra_or_malformed_bytes(self):
        for bad in (HEADER.replace(b").", b")"), HEADER.replace(b").", b"). private output"),
                    HEADER.replace(b"(", b"(\xff"), HEADER.replace(b"\r", b"\x00"), HEADER.replace(b"-", b"")):
            with self.subTest(header=bad):
                self.reject(bad + FINISHED)

    def test_duplicate_header_in_one_read_is_ambiguous(self):
        self.reject(HEADER + HEADER + FINISHED)
        self.assertIn("Duplicate boot header", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_conflicting_header_after_progress_stops_observation(self):
        self.reject(HEADER, SYSTEM_APP, OTHER_HEADER, FINISHED)
        self.assertEqual(self.read.call_count, 3)
        self.assert_closed(killed=True)

    def test_trailing_partial_second_header_invalidates_terminal_status(self):
        self.reject(HEADER, FINISHED, OTHER_HEADER[:-1])
        self.assertIn("Incomplete boot record at EOF", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_duplicate_header_after_finished_is_not_hidden_by_early_exit(self):
        self.child.returncode = 0
        self.reject(HEADER, FINISHED, HEADER)
        self.assert_closed(killed=False)

    def test_silent_observer_times_out_and_joins(self):
        self.reject(None, error=subprocess.TimeoutExpired)
        self.assertEqual(self.now, 1030)
        self.assertIn("Last reported boot phase: unavailable", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_partial_observer_times_out_without_publishing_bytes(self):
        self.reject(self.after(5, HEADER[:-1]), None, error=subprocess.TimeoutExpired)
        self.assertEqual(self.limits, [30, 25])
        self.assertIn("Last reported boot phase: unknown", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_partial_header_followed_by_delayed_success_never_extends_budget(self):
        self.reject(self.after(25, HEADER[:9]), self.after(6, HEADER[9:] + FINISHED), error=subprocess.TimeoutExpired)
        self.assertEqual(self.limits, [30, 5])
        self.assert_closed(killed=True)

    def test_eof_after_unterminated_crlf_cannot_complete_terminal_record(self):
        self.reject(HEADER, FINISHED[:-1])
        self.assertIn("Incomplete boot record at EOF", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_late_eof_does_not_validate_an_on_time_terminal_record(self):
        self.reject(HEADER, FINISHED, self.after(181, b""), error=subprocess.TimeoutExpired)
        self.assert_closed(killed=False)

    def test_primary_identity_by_itself_does_not_count_as_ready(self):
        self.reject(HEADER)
        self.assert_closed(killed=False)

    def test_system_app_progress_and_zero_exit_do_not_replace_terminal_status(self):
        self.reject(HEADER, SYSTEM_APP, SYSTEM_APP)
        self.assertIn("Missing terminal boot status", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_finished_text_alone_is_insufficient(self):
        self.reject(HEADER, b"    Finished\r\n")
        self.assert_closed(killed=True)

    def test_partial_terminal_status_is_not_a_finished_record(self):
        self.reject(HEADER, FINISHED.split(b"\n")[0])
        self.assert_closed(killed=False)

    def test_terminal_record_requires_exact_success_state_and_format(self):
        for bad in (FINISHED.replace(b"YES", b"NO"), FINISHED.replace(b"4294967295", b"4"),
                    FINISHED.replace(b"01:18", b"01:68"), b"private output " + FINISHED, b"Status=bogus\n"):
            with self.subTest(record=bad):
                self.reject(HEADER, bad)

    def test_conflicting_readiness_records_are_never_combined(self):
        for tail in (FINISHED, BOOTED, SYSTEM_APP):
            with self.subTest(tail=tail):
                self.reject(HEADER, FINISHED, tail)

    def test_warm_marker_cannot_follow_unfinished_migration(self):
        self.reject(HEADER, b"Status=2, isTerminal=NO, Elapsed=00:12.\n", BOOTED)

    def test_migration_failure_in_same_read_as_progress_wins(self):
        self.reject(HEADER, b"Data Migra", b"tion Failed\n" + SYSTEM_APP + FINISHED)
        self.assertIn("iPhone migration failed", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_migration_failure_status_rejects_each_readiness_path(self):
        for target, header, state in [(PRIMARY, HEADER, "Shutdown"), (PRIMARY, HEADER, "Booted"),
                                      (SECONDARY, OTHER_HEADER, "Shutdown")]:
            with self.subTest(primary=target == PRIMARY, state=state):
                self.monitor = ["bootstatus", target, "-b"] if state == "Shutdown" else ["bootstatus", target]
                self.stream(header, b"Status=3, isTerminal=YES, Elapsed=00:27.\n", FINISHED)
                with self.assertRaisesRegex(ValueError, "Incomplete simulator boot"):
                    widths.boot_phone(target, state, primary=target == PRIMARY)

    def test_migration_failure_rejects_successful_bootstatus(self):
        self.child.returncode = 0
        self.reject(HEADER, SYSTEM_APP, b"  Data Migration Failed\r\n")
        self.assertEqual(self.calls, [["bootstatus", PRIMARY, "-b"]])
        self.assert_closed(killed=False)

    def test_late_migration_error_after_terminal_status_is_not_discarded(self):
        self.reject(HEADER, FINISHED, b"Data Migration Failed")
        self.assertIn("iPhone migration failed", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_fragmented_numeric_failure_without_newline_aborts_the_live_monitor(self):
        self.reject(HEADER, SYSTEM_APP, b"Sta", b"tus=3,", None)
        self.assertIn("iPhone migration failed", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_early_readiness_failure_does_not_wait_for_deadline(self):
        self.elapsed = {"launch": 2}
        self.exit_status = 1
        self.reject(HEADER, self.after(90, SYSTEM_APP), error=subprocess.CalledProcessError)
        self.assertEqual(self.now, 1092)
        self.assert_closed(killed=False)

    def test_nonzero_exit_cannot_be_overridden_by_valid_buffered_output(self):
        self.child.returncode = self.exit_status = 73
        error = self.reject(HEADER + FINISHED, error=subprocess.CalledProcessError)
        self.assertEqual(error.returncode, 73)
        self.assertIn("Boot monitor exited unsuccessfully", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_system_app_timeout_keeps_only_last_phase(self):
        first = b"Status=2, isTerminal=NO, Elapsed=00:12.\nWaiting on Data Migration\n"
        self.reject(HEADER, first, SYSTEM_APP, b"Waiting on System App\n", b"private output", None,
                    error=subprocess.TimeoutExpired)
        log = self.log.getvalue()
        self.assertIn("Last reported boot phase: system app", log)
        self.assertNotIn("migration", log.lower())
        self.assertNotIn("Waiting on", log)
        self.assertEqual(self.now, 1180)
        self.assert_closed(killed=True)

    def test_bootstatus_timeout_with_unknown_progress(self):
        self.reject(HEADER, b"Status=97, isTerminal=NO, Elapsed=00:12.\n", None, error=subprocess.TimeoutExpired)
        self.assertIn("Last reported boot phase: unknown", self.log.getvalue())
        self.assertNotIn("97", self.log.getvalue())

    def test_eof_does_not_extend_wait_or_lose_timeout_phase(self):
        self.elapsed = {"launch": 3}
        self.exit_status = subprocess.TimeoutExpired("private output", 132)
        self.reject(HEADER, self.after(45, b"Status=2, isTerminal=NO, Elapsed=00:45.\n"),
                    error=subprocess.TimeoutExpired)
        self.child.wait.assert_any_call(timeout=132)
        self.assert_closed(killed=True)
        self.assertIn("Last reported boot phase: data migration", self.log.getvalue())

    def test_terminal_record_does_not_bypass_stream_deadline(self):
        self.reject(HEADER, FINISHED, None, error=subprocess.TimeoutExpired)
        self.assertIn("Last reported boot phase: finished", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_slow_readiness_reaches_shared_deadline_without_extending_it(self):
        self.elapsed = {"launch": 2, "wait": 5}
        self.stream(self.after(28, HEADER), self.after(145, FINISHED))
        self.primary()
        self.assertEqual(self.limits, [28, 150, 5])
        self.assertIn("iPhone ready in 180.000s", self.log.getvalue())

    def test_late_bootstatus_reports_progress_but_still_fails(self):
        self.reject(HEADER, self.after(181, FINISHED), error=subprocess.TimeoutExpired, state="Booted")
        self.assertIn("Last reported boot phase: finished", self.log.getvalue())
        self.assertEqual(self.calls, [["bootstatus", PRIMARY]])

    def test_late_zero_exit_rejected(self):
        self.elapsed = {"wait": 181}
        self.reject(HEADER + FINISHED, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=False)

    def test_cleanup_time_is_part_of_the_same_startup_deadline(self):
        self.elapsed = {"wait": 179, "cleanup": 2}
        self.reject(HEADER, FINISHED, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=False)

    def test_terminal_allocation_error_never_launches_a_fallback(self):
        self.openpty.side_effect = OSError("private output")
        self.reject(error=OSError)
        self.launch.assert_not_called()
        self.close.assert_not_called()

    def test_primary_launch_error_closes_both_descriptors_without_wait_or_retry(self):
        self.launch.side_effect = OSError("private output")
        self.reject(error=OSError)
        self.launch.assert_called_once()
        self.assertEqual(self.close.call_args_list, [call(9), call(8)])
        self.child.wait.assert_not_called()

    def test_writer_close_error_stops_and_reaps_monitor(self):
        self.close.side_effect = [OSError("private output"), None]
        self.reject(error=OSError)
        self.read.assert_not_called()
        self.assert_closed(killed=True)

    def test_read_error_after_identity_joins_live_child(self):
        self.reject(HEADER, OSError("private output"), error=OSError)
        self.assert_closed(killed=True)

    def test_wait_error_after_exact_match_still_reaps_and_fails(self):
        self.exit_status = OSError("private output")
        self.reject(HEADER, FINISHED, error=OSError)
        self.assert_closed(killed=True)

    def test_reader_close_error_after_success_fails_closed(self):
        self.close.side_effect = [None, OSError("private output")]
        self.reject(HEADER, FINISHED, error=OSError)
        self.assert_closed(killed=False)

    def test_poll_error_still_kills_and_reaps_live_child(self):
        self.child.poll.side_effect = OSError("private output")
        self.reject(HEADER, None, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)
        self.assertIn("cleanup failed", self.log.getvalue())

    def test_failed_kill_cannot_skip_reaping_or_hide_timeout(self):
        self.child.kill.side_effect = OSError("private output")
        self.reject(None, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)
        self.assertIn("cleanup failed", self.log.getvalue())

    def test_failed_reader_close_preserves_original_wait_timeout(self):
        self.close.side_effect = [None, OSError("private output")]
        self.exit_status = subprocess.TimeoutExpired("private output", 180, output=PRIMARY.encode())
        error = self.reject(HEADER, FINISHED, error=subprocess.TimeoutExpired)
        self.assertIs(error, self.exit_status)
        self.assert_closed(killed=True)
        self.assertIn("cleanup failed", self.log.getvalue())

    def test_failed_reap_closes_descriptor_and_preserves_timeout(self):
        self.child.wait.side_effect = OSError("private output")
        self.reject(HEADER, None, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)
        self.assertIn("cleanup failed", self.log.getvalue())

    def test_exited_child_at_timeout_is_reaped_without_kill(self):
        self.child.returncode = 1
        self.reject(HEADER, None, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=False)

    def test_secondary_gets_its_own_budget_after_shutdown_and_recheck(self):
        self.configure_runner_basics()
        self.elapsed = {"shutdown": 40}
        self.secondary(self.after(20, OTHER_HEADER + BOOTING), self.after(130, SYSTEM_APP), self.after(25, FINISHED))
        self.assertEqual(self.calls, [
            ["list", "devices", "available", "-j"],
            ["shutdown", PRIMARY],
            ["list", "devices", "available", "-j"],
            ["bootstatus", SECONDARY, "-b"],
        ])
        self.assertEqual(self.limits, [30, 160, 30, 5])
        self.assertEqual(self.now, 1215)
        self.assertIn("iPhone ready in 175.000s", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_secondary_fixture_starts_only_after_monitor_and_terminal_are_closed(self):
        def ready(target, derived):
            self.assertEqual(target, SECONDARY)
            self.assertEqual(derived, self.root)
            self.assert_closed(killed=False)
            self.assertEqual(self.child.returncode, 0)
            self.assertIn("iPhone ready", self.log.getvalue())

        self.build.side_effect = ready
        self.fixture.side_effect = ready
        self.responses["list"] = json.dumps(inventory())
        self.secondary(OTHER_HEADER, SYSTEM_APP, FINISHED)
        self.assertEqual(self.calls, [
            ["list", "devices", "available", "-j"], ["bootstatus", SECONDARY, "-b"],
        ])

    def test_secondary_requires_matching_runtime_and_confirmed_shutdown(self):
        booted = inventory("Booted")
        mismatch = inventory()
        mismatch["devices"]["other"] = [mismatch["devices"][RUNTIME].pop()]
        for states, stages in [
            ([booted, booted], ["list", "shutdown", "list"]),
            ([inventory("Shutdown", "Booted")], ["list"]),
            ([mismatch], ["list"]),
            ([inventory("Booting")], ["list"]),
            ([booted, inventory("Shutdown", "Booting")], ["list", "shutdown", "list"]),
        ]:
            with self.subTest(stages=stages):
                self.calls.clear()
                self.responses["list"] = [json.dumps(state) for state in states]
                self.secondary(error=ValueError)
                self.assertEqual([args[0] for args in self.calls], stages)
                self.openpty.assert_not_called()

    def test_secondary_identity_must_not_change_during_shutdown(self):
        changed = inventory()
        changed["devices"][RUNTIME][1]["udid"] = "33333333-3333-3333-3333-333333333333"
        self.responses["list"] = [json.dumps(inventory("Booted")), json.dumps(changed)]
        self.secondary(error=ValueError)
        self.launch.assert_not_called()

    def test_secondary_list_failure_does_not_attempt_shutdown(self):
        self.responses["list"] = subprocess.TimeoutExpired("private output", 30)
        self.secondary(error=subprocess.TimeoutExpired)
        self.assertEqual(self.calls, [["list", "devices", "available", "-j"]])

    def test_primary_shutdown_failure_prevents_secondary_boot(self):
        self.responses["shutdown"] = subprocess.CalledProcessError(1, "private output")
        self.secondary(error=subprocess.CalledProcessError)
        self.assertEqual(self.calls[-1], ["shutdown", PRIMARY])
        self.openpty.assert_not_called()

    def test_secondary_requires_available_unique_devices_after_recheck(self):
        for field, value in (("isAvailable", False), ("name", "private output"),
                             ("deviceTypeIdentifier", None), ("udid", PRIMARY)):
            with self.subTest(field=field):
                data = inventory()
                data["devices"][RUNTIME][1][field] = value
                self.responses["list"] = [json.dumps(inventory("Booted")), json.dumps(data)]
                self.secondary(error=ValueError)
                self.launch.assert_not_called()

    def test_secondary_requires_the_selected_developer_even_after_shutdown(self):
        self.lookup.side_effect = OSError("private output")
        self.secondary(error=OSError)
        self.lookup.assert_called_once()
        self.assertEqual([args[0] for args in self.calls], ["list", "shutdown", "list"])

    def test_secondary_boot_error_does_not_retry_or_install(self):
        self.exit_status = 1
        self.secondary(OTHER_HEADER, BOOTING, error=subprocess.CalledProcessError)
        self.assertEqual(self.calls[-1], ["bootstatus", SECONDARY, "-b"])
        self.assert_closed(killed=False)

    def test_secondary_deadline_can_prevent_or_interrupt_readiness(self):
        for elapsed in (180, 181):
            with self.subTest(elapsed=elapsed):
                self.responses["list"] = json.dumps(inventory())
                self.openpty.side_effect = self.after(elapsed, (8, 9))
                self.close.reset_mock()
                self.secondary(error=subprocess.TimeoutExpired)
                self.launch.assert_not_called()
                self.assertEqual(self.close.call_args_list, [call(9), call(8)])
        self.openpty.side_effect = None
        self.close.reset_mock()
        self.elapsed = {"launch": 30}
        self.secondary(OTHER_HEADER + FINISHED, error=subprocess.TimeoutExpired)
        self.read.assert_not_called()
        self.assert_closed(killed=True)

    def test_secondary_launch_debits_cap_without_shared_window_or_schedule(self):
        self.elapsed = {"launch": 7}
        self.secondary(self.after(23, OTHER_HEADER), self.after(2, BOOTING), self.after(73, FINISHED))
        self.assertEqual(self.limits, [23, 150, 148, 75])
        self.assertIn("iPhone ready in 105.000s", self.log.getvalue())
        self.assert_closed(killed=False)

    def test_late_secondary_identity_match_stops_before_readiness_and_fixture(self):
        self.elapsed = {"launch": 8}
        self.secondary(self.after(23, OTHER_HEADER), FINISHED, error=subprocess.TimeoutExpired)
        self.assertEqual(self.limits, [22])
        self.assert_closed(killed=True)

    def test_secondary_launch_failure_never_waits_or_retries(self):
        self.launch.side_effect = OSError("private output")
        self.secondary(error=OSError)
        self.launch.assert_called_once()
        self.child.wait.assert_not_called()
        self.assertEqual(self.close.call_args_list, [call(9), call(8)])

    def test_secondary_late_success_never_starts_fixture(self):
        self.secondary(
            self.after(20, OTHER_HEADER), self.after(155, SYSTEM_APP), self.after(6, FINISHED),
            error=subprocess.TimeoutExpired,
        )
        self.assertEqual(self.limits, [30, 160, 5])
        self.assert_closed(killed=True)

    def test_secondary_wait_timeout_after_identity_prevents_fixture(self):
        self.exit_status = subprocess.TimeoutExpired("private output", 180)
        self.secondary(OTHER_HEADER, FINISHED, error=subprocess.TimeoutExpired)
        self.assert_closed(killed=True)

    def test_secondary_cleanup_delay_blocks_fixture(self):
        self.elapsed = {"wait": 29, "cleanup": 2}
        self.secondary(OTHER_HEADER, self.after(150, FINISHED), error=subprocess.TimeoutExpired)
        self.assert_closed(killed=False)

    def test_secondary_nonzero_exit_even_with_complete_output_blocks_fixture(self):
        self.exit_status = 1
        self.secondary(OTHER_HEADER + FINISHED, error=subprocess.CalledProcessError)
        self.assert_closed(killed=False)

    def test_secondary_monitor_must_name_the_right_target_before_fixture(self):
        self.secondary(OTHER_HEADER.replace(SECONDARY.encode(), PRIMARY.encode()), FINISHED, error=ValueError)
        self.assert_closed(killed=True)

    def test_secondary_migration_error_in_header_read_blocks_fixture(self):
        self.secondary(OTHER_HEADER + b"Status=3, isTerminal=YES\n" + SYSTEM_APP, error=ValueError)
        self.assertIn("iPhone migration failed", self.log.getvalue())
        self.assert_closed(killed=True)

    def test_secondary_migration_after_progress_stops_before_fixture(self):
        self.secondary(OTHER_HEADER, SYSTEM_APP, b"Data Migration Failed", error=ValueError)
        self.assert_closed(killed=True)

    def test_secondary_partial_header_stops_before_fixture(self):
        self.secondary(OTHER_HEADER[:-1], None, error=subprocess.TimeoutExpired)
        self.assertEqual(self.now, 1030)
        self.assert_closed(killed=True)

    def test_secondary_stream_failure_after_identity_is_fatal(self):
        self.secondary(OTHER_HEADER, OSError("private output"), error=OSError)
        self.assert_closed(killed=True)

    def test_secondary_reader_cleanup_error_after_completion_is_fatal(self):
        self.close.side_effect = [None, OSError("private output")]
        self.secondary(OTHER_HEADER, FINISHED, error=OSError)
        self.assert_closed(killed=False)

    def test_primary_outputs_are_only_recorded_after_verified_readiness(self):
        self.responses["list"] = json.dumps(inventory())
        output = self.root / "output"
        self.runner.update(SECOND_WIDTH="true", GITHUB_OUTPUT=str(output))
        self.stream(HEADER, SYSTEM_APP, FINISHED)
        with patch.object(widths, "mask_phone") as mask:
            widths.prepare_primary()
        self.assertEqual(mask.call_args_list, [call(PRIMARY), call(SECONDARY)])
        self.assertEqual(output.read_text().splitlines(), [f"udid={PRIMARY}", f"secondary={SECONDARY}"])
        self.assertEqual(self.calls, [["list", "-j"], ["bootstatus", PRIMARY, "-b"]])
        self.assert_closed(killed=False)

    def test_failed_primary_never_publishes_selection_or_launches_suite(self):
        self.responses["list"] = json.dumps(inventory("Booted"))
        output = self.root / "output"
        self.runner.update(SECOND_WIDTH="false", GITHUB_OUTPUT=str(output))
        self.monitor = ["bootstatus", PRIMARY]
        self.stream(OTHER_HEADER, FINISHED)
        with patch.object(widths, "mask_phone"), patch.object(widths, "run") as suite:
            self.assertNotEqual(widths.dispatch(["prepare"]), 0)
            suite.assert_not_called()
        self.assertFalse(output.exists())
        self.assert_closed(killed=True)


class SelectionTests(unittest.TestCase):
    def setUp(self):
        self.log = io.StringIO()
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(redirect_stdout(self.log))
        stack.enter_context(redirect_stderr(self.log))
        self.data = inventory()
        self.runtime = self.data["runtimes"][0]
        self.devices = self.data["devices"][RUNTIME]

    def tearDown(self):
        for value in (PRIMARY, SECONDARY, "private output"):
            self.assertNotIn(value, self.log.getvalue())

    def reject(self):
        with self.assertRaises(ValueError):
            widths.selected_phones(self.data, True)

    def test_primary_only_does_not_require_secondary_model_or_device(self):
        self.devices.pop()
        self.runtime["supportedDeviceTypes"].pop()
        chosen, other = widths.selected_phones(self.data, False)
        self.assertEqual(chosen["udid"], PRIMARY)
        self.assertIsNone(other)

    def test_selection_is_independent_of_inventory_order(self):
        self.devices.reverse()
        chosen, other = widths.selected_phones(self.data, True)
        self.assertEqual((chosen["udid"], other["udid"]), (PRIMARY, SECONDARY))

    def test_missing_secondary_in_two_width_job_has_no_fallback(self):
        self.devices[1] = phone("iPhone 17 Pro", SECONDARY, "Shutdown")
        self.reject()

    def test_missing_primary_never_falls_back_to_available_larger_model(self):
        self.devices.pop(0)
        with self.assertRaises(ValueError):
            widths.selected_phones(self.data, False)

    def test_unavailable_or_wrong_runtime_rejected(self):
        for field, value in (("version", "27.2"), ("name", "tvOS 26.5"), ("identifier", "wrong"),
                             ("isAvailable", False), ("isAvailable", 1)):
            with self.subTest(field=field), patch.dict(self.runtime, {field: value}):
                self.reject()

    def test_multiple_matching_runtimes_are_ambiguous(self):
        self.data["runtimes"].append(self.runtime.copy())
        self.reject()

    def test_secondary_on_different_runtime_is_never_selected(self):
        self.data["devices"]["other"] = [self.devices.pop()]
        self.reject()

    def test_selected_runtime_must_support_both_requested_types(self):
        self.runtime["supportedDeviceTypes"].pop()
        self.reject()

    def test_unavailable_or_renamed_device_is_not_eligible(self):
        for field, value in (("name", "private output"), ("deviceTypeIdentifier", "wrong"),
                             ("isAvailable", False), ("isAvailable", "YES")):
            with self.subTest(field=field), patch.dict(self.devices[0], {field: value}):
                self.reject()

    def test_duplicate_available_role_is_ambiguous_even_with_different_identifier(self):
        self.devices.append(phone("iPhone 17", "33333333-3333-3333-3333-333333333333", "Shutdown"))
        self.reject()

    def test_same_identifier_cannot_fill_two_roles(self):
        self.devices[1]["udid"] = PRIMARY
        self.reject()

    def test_invalid_selected_uuid_rejected_before_use_as_workflow_output(self):
        for wrong in (None, "booted", PRIMARY + "\nprivate output", PRIMARY.replace("-", "")):
            with self.subTest(value=wrong), patch.dict(self.devices[0], udid=wrong):
                self.reject()

    def test_booted_secondary_is_rejected_before_starting_primary(self):
        self.devices[1]["state"] = "Booted"
        self.reject()

    def test_ambiguous_second_device_identity_across_runtimes_is_rejected(self):
        self.data["devices"]["other"] = [self.devices[1].copy()]
        self.reject()


def fixture_app(derived):
    return derived / "Build/Products/Debug-iphonesimulator/RealCoffeeiOS.app"


def fixture_info():
    return {
        "CFBundleIdentifier": "io.damao.realcoffee.ios",
        "CFBundleExecutable": "RealCoffeeiOS",
        "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
        "RCAllowStorageFallback": "YES",
    }


class FixtureTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.commands = stack.enter_context(patch.object(widths, "simctl"))
        self.sleep = stack.enter_context(patch.object(widths.time, "sleep"))
        self.bundle = "io.damao.realcoffee.ios"
        self.app = fixture_app(self.root)
        self.app.mkdir(parents=True)
        (self.app / "RealCoffeeiOS").touch(mode=0o755)
        self.info = fixture_info()
        stack.enter_context(redirect_stdout(io.StringIO()))

    def start(self):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        widths.start_secondary_fixture(SECONDARY, self.root)

    def test_fixture_rejects_a_missing_executable_before_install(self):
        (self.app / "RealCoffeeiOS").unlink()
        with self.assertRaises(ValueError):
            self.start()
        self.commands.assert_not_called()

    def test_fixture_rejects_links_to_previous_products(self):
        previous = self.root / "Previous.app"
        self.app.rename(previous)
        self.app.symlink_to(previous)
        with self.assertRaises(ValueError):
            self.start()
        self.commands.assert_not_called()

    def test_fixture_runs_only_the_synthetic_launch_with_bounded_commands(self):
        self.start()
        self.assertEqual(self.commands.call_args_list, [
            call("install", SECONDARY, self.app, timeout=60),
            call("launch", SECONDARY, self.bundle, "-rcUITestFixture", timeout=60),
            call("terminate", SECONDARY, self.bundle, timeout=30),
        ])
        self.sleep.assert_called_once_with(5)

    def test_fixture_rejects_non_simulator_or_unexpected_application(self):
        for key in tuple(self.info):
            with self.subTest(key=key), patch.dict(self.info, {key: "private output"}):
                with self.assertRaises(ValueError):
                    self.start()
                self.commands.assert_not_called()

    def test_failed_fixture_launch_still_attempts_checked_termination(self):
        self.commands.side_effect = [None, subprocess.TimeoutExpired("private output", 60), None]
        with self.assertRaises(subprocess.TimeoutExpired):
            self.start()
        self.sleep.assert_not_called()
        self.assertEqual(self.commands.call_args, call("terminate", SECONDARY, self.bundle, timeout=30))

    def test_failed_fixture_termination_cannot_start_a_test_suite(self):
        self.commands.side_effect = [None, None, subprocess.CalledProcessError(1, "private output")]
        with self.assertRaises(subprocess.CalledProcessError):
            self.start()


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        workflow = Path(__file__).resolve().parents[1] / ".github/workflows/apple.yml"
        self.macos, ios = workflow.read_text().split("\n  ios:\n", 1)
        self.ios, self.review = ios.split("      - name: Require the iOS review summary\n")

    def test_apple_change_detection_excludes_only_comment_lint(self):
        changes = self.macos.split("\n  macos:\n", 1)[0]
        detector = changes.split("      - name: Detect Apple-relevant changes\n", 1)[1]
        script = textwrap.dedent(detector.split("        run: |\n", 1)[1])
        lint_files = ("scripts/lint_no_comments.py", "scripts/test_lint_no_comments.py")
        cases = (
            (lint_files, "generator=false\nrun=false\n"),
            ((*lint_files, "apple/RealCoffeeiOS/App.swift"), "generator=false\nrun=true\n"),
            (("scripts/lint_no_comments.py.extra",), "generator=false\nrun=true\n"),
            ((".github/workflows/apple.yml",), "generator=true\nrun=true\n"),
            (("apple/RealCoffeeiOS/Views/iOSGeneratorView.swift",), "generator=true\nrun=true\n"),
            (("crates/rc-core/src/generator.rs",), "generator=true\nrun=true\n"),
            (("scripts/generator_widths.py",), "generator=true\nrun=true\n"),
            (("scripts/test_generator_widths.py",), "generator=true\nrun=true\n"),
            (("scripts/hosted.py",), "generator=true\nrun=true\n"),
            (("scripts/hosted_apple.py",), "generator=true\nrun=true\n"),
            (("scripts/test_hosted.py",), "generator=true\nrun=true\n"),
            (("scripts/deadline",), "generator=true\nrun=true\n"),
            (("apple/RealCoffeeiOS/Views/Settings.swift",), "generator=false\nrun=true\n"),
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            output = root / "output"

            def git(*args):
                command = [
                    "git",
                    "-c", "user.name=Test",
                    "-c", "user.email=test@example.com",
                    "-c", "commit.gpgSign=false",
                    "-c", "core.hooksPath=/dev/null",
                    *args,
                ]
                return subprocess.check_output(command, cwd=root, text=True).strip()

            def detect(base, head, event):
                output.write_text("")
                env = {
                    **os.environ,
                    "EVENT_NAME": event,
                    "PR_BASE": base,
                    "PR_HEAD": head,
                    "PUSH_BEFORE": base,
                    "PUSH_AFTER": head,
                    "GITHUB_OUTPUT": str(output),
                    "GITHUB_STEP_SUMMARY": str(root / "summary"),
                }
                subprocess.run(["bash", "-c", script], cwd=root, env=env, check=True)
                return output.read_text()

            git("init", "-q")
            git("commit", "--allow-empty", "-qm", "Base")
            base = git("rev-parse", "HEAD")
            for index, (paths, expected) in enumerate(cases):
                with self.subTest(paths=paths):
                    for name in paths:
                        path = root / name
                        path.parent.mkdir(parents=True, exist_ok=True)
                        path.write_text(f"{index}\n")
                    git("add", "--", *paths)
                    git("commit", "-qm", "Change")
                    head = git("rev-parse", "HEAD")
                    self.assertEqual(detect(base, head, "pull_request"), expected)
                    self.assertEqual(detect(base, head, "push"), expected)
                    base = head
            self.assertEqual(detect("0" * 40, base, "push"), "run=true\n")

    def test_only_the_verified_summary_can_be_uploaded(self):
        self.assertEqual(self.review, """        id: review
        if: ${{ !cancelled() && steps.kit.outcome == 'success' && steps.revision.outcome == 'success' }}
        env:
          ELIGIBLE: ${{ steps.ios_tests.outputs.review }}
        run: |
          if [[ "$ELIGIBLE" != true ]]; then
            echo "::error::Missing or ineligible iOS test evidence"
            exit 1
          fi
          test -s "$REVIEW_DIR/summary.txt"
      - name: Upload the iOS review summary
        if: ${{ !cancelled() && steps.review.outcome == 'success' }}
        uses: actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9
        with:
          name: ios-review-${{ github.run_id }}-${{ github.run_attempt }}
          retention-days: 3
          if-no-files-found: error
          path: ${{ runner.temp }}/review/summary.txt
""")

    def test_hosted_execution_runs_once_and_checks_the_revision_before_review(self):
        self.assertEqual(self.ios.count('scripts/generator_widths.py" kit --hosted'), 1)
        self.assertEqual(self.ios.count("scripts/generator_widths.py --hosted"), 1)
        self.assertEqual(self.ios.count("scripts/hosted.py revision"), 2)
        self.assertLess(self.ios.index("scripts/hosted.py revision"), self.ios.index("scripts/generator_widths.py prepare"))
        self.assertLess(self.ios.index("scripts/generator_widths.py --hosted"), self.ios.rindex("scripts/hosted.py revision"))
        self.assertIn("steps.kit.outputs.kit_command_passed == 'true'", self.ios)
        self.assertIn("steps.ios_tests.outcome == 'failure'", self.ios)
        self.assertNotIn("continue-on-error", self.ios)

    def test_standard_independent_xcode_jobs_and_simulator_architectures(self):
        for job in (self.macos, self.ios):
            self.assertIn("runs-on: macos-26", job)
            self.assertIn("/Applications/Xcode_26.6.app", job)
            self.assertNotIn("upload-artifact", job)
        self.assertIn("    timeout-minutes: 60", self.ios.splitlines())
        self.assertIn("targets: aarch64-apple-ios,aarch64-apple-ios-sim,x86_64-apple-ios", self.ios)
        self.assertIn("swift test --package-path apple/Packages/RealCoffeeKit", self.macos)

    def test_prepare_does_not_remove_or_reschedule_cache_setup(self):
        prepare = self.ios.index("xcrun simctl runtime dyld_shared_cache update --all")
        boot = self.ios.index("scripts/generator_widths.py prepare")
        self.assertLess(prepare, boot)
        self.assertLess(boot, self.ios.index("./scripts/build-apple-rust.sh --ios"))
        self.assertNotIn("IOS_RUNTIME_CACHE_OUTCOME", self.ios)

    def test_workflow_keeps_kit_and_app_steps_bound_to_the_selected_primary(self):
        self.assertEqual(self.ios.count("PRIMARY: ${{ steps.sim.outputs.udid }}"), 2)
        self.assertEqual(self.ios.count("SECOND_WIDTH: ${{ needs.changes.outputs.generator != 'false' }}"), 2)
        self.assertIn("working-directory: apple/Packages/RealCoffeeKit", self.ios)
        self.assertIn('scripts/generator_widths.py" kit', self.ios)
        self.assertIn("SECONDARY: ${{ steps.sim.outputs.secondary }}", self.ios)


def width_activity(points):
    return json.dumps([{"title": f"Generator width {points} pt"}]).encode()


def endpoint_activity_report(case, nodes, *, array=False):
    run = {"activities": nodes}
    return {
        "testIdentifier": case,
        "testName": case.split("/", 1)[1],
        "testRuns": [run] if array else run,
    }


def destination(udid, model):
    return {
        "deviceId": udid,
        "deviceName": "private output",
        "modelName": model,
        "osVersion": "26.5",
        "platform": "iOS Simulator",
    }


def kit_cases():
    cases = [{"nodeType": "Test Case", "result": "Passed", "nodeIdentifier": "Example/regular()"}]
    for name in sorted(widths.KIT_LIVE_CASES):
        cases.append({
            "nodeType": "Test Case", "nodeIdentifier": name, "result": "Skipped",
            "children": [{"nodeType": "Failure Message", "name": "private output"}],
        })
    return cases


def kit_bundle():
    return {"nodeType": "Unit test bundle", "name": "RealCoffeeKitTests", "children": kit_cases()}


def kit_report():
    return {"devices": [destination(PRIMARY, "iPhone 17")], "testNodes": [kit_bundle()]}


def app_report(cases, udid, model, *, failed=None):
    tests = []
    for name in sorted(cases):
        result = "Failed" if name == failed else "Passed"
        tests.append({"nodeType": "Test Case", "nodeIdentifier": name, "result": result})
    bundles = [{"nodeType": "UI test bundle", "name": widths.UI, "children": tests}]
    if udid == PRIMARY:
        for name in ("RealCoffeeiOSTests", "RealCoffeeiOSAutoFillTests"):
            unit = {"nodeType": "Test Case", "result": "Passed"}
            bundles.append({"nodeType": "Unit test bundle", "name": name, "children": [unit]})
    return {"devices": [destination(udid, model)], "testNodes": bundles}


class SecondaryBuildTests(unittest.TestCase):
    stages = ["test", "boot", "build-for-testing", "install", "launch", "terminate", "test-without-building"]

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.log = io.StringIO()
        stack.enter_context(redirect_stdout(self.log))
        stack.enter_context(redirect_stderr(self.log))
        self.primary = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.plist = plistlib.dumps(fixture_info())
        self.write_app(self.primary)
        self.derived = None
        self.commands = {}
        self.paths = []
        self.steps = []
        self.codes = {}
        self.now = 0
        self.produce_result = True
        self.secondary = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
        runner = {
            "PRIMARY": PRIMARY, "SECONDARY": SECONDARY, "SECOND_WIDTH": "true",
            "GITHUB_WORKSPACE": "/private output/workspace", "RUNNER_TEMP": RUNNER_TEMP,
        }
        stack.enter_context(patch.dict(os.environ, runner))
        stack.enter_context(patch.object(widths, "DERIVED_DATA", self.primary))
        stack.enter_context(patch.object(widths, "expected_cases", return_value=widths.REQUIRED))
        stack.enter_context(patch.object(widths, "simulator_states", return_value=("Shutdown", "Shutdown")))
        stack.enter_context(patch.object(widths, "boot_phone", side_effect=self.boot))
        stack.enter_context(patch.object(widths.time, "monotonic", lambda: self.now))
        self.sleep = stack.enter_context(patch.object(widths.time, "sleep"))
        stack.enter_context(patch.object(widths.subprocess, "run", side_effect=self.execute))
        stack.enter_context(patch.object(widths.subprocess, "check_output", side_effect=self.evidence))
        activities = [width_activity(402)] * 4 + [width_activity(440)] * 4
        stack.enter_context(patch.object(widths, "test_activities", side_effect=activities))

    def tearDown(self):
        for path in self.paths:
            self.assertFalse(path.parent.exists())
            self.assertNotIn(str(path.parent), self.log.getvalue())
        if self.derived is not None:
            self.assertFalse(self.derived.exists())
            self.assertNotIn(str(self.derived), self.log.getvalue())
        for value in (PRIMARY, SECONDARY, "private output", str(self.primary)):
            self.assertNotIn(value, self.log.getvalue())

    def write_app(self, derived):
        app = fixture_app(derived)
        app.mkdir(parents=True)
        (app / "RealCoffeeiOS").touch(mode=0o755)
        (app / "Info.plist").write_bytes(self.plist)

    def boot(self, target, state, *, primary):
        self.assertEqual((target, state, primary), (SECONDARY, "Shutdown", False))
        self.steps.append("boot")

    def execute(self, command, *, stdout, stderr, **options):
        self.now += 2
        if command[0] == "xcodebuild":
            stage = "kit" if "RealCoffeeKit" in command else command[1]
            self.commands[stage] = command
            if stage == "build-for-testing":
                self.derived = command[command.index("-derivedDataPath") + 1]
                self.assertNotEqual(self.derived, self.primary)
                self.assertEqual(list(self.derived.iterdir()), [])
                self.assertEqual(self.derived.stat().st_mode & 0o077, 0)
                if self.plist is not None:
                    self.write_app(self.derived)
            else:
                result = command[command.index("-resultBundlePath") + 1]
                self.assertNotIn(result, self.paths)
                self.assertFalse(result.exists())
                self.paths.append(result)
                if stage in ("kit", "test") or self.produce_result:
                    result.mkdir()
        else:
            self.assertEqual(command[:2], ["xcrun", "simctl"])
            self.assertTrue(options["check"])
            self.assertEqual((stdout, stderr), (subprocess.DEVNULL, subprocess.DEVNULL))
            stage = command[2]
            bundle = "io.damao.realcoffee.ios"
            expected = {
                "install": ([SECONDARY, fixture_app(self.derived)], 60),
                "launch": ([SECONDARY, bundle, "-rcUITestFixture"], 60),
                "terminate": ([SECONDARY, bundle], 30),
            }
            self.assertEqual((command[3:], options["timeout"]), expected[stage])
        self.steps.append(stage)
        code = self.codes.get(stage, 0)
        if isinstance(code, Exception):
            raise code
        result = subprocess.CompletedProcess(command, code, stdout=b"private output")
        if options.get("check"):
            result.check_returncode()
        return result

    def evidence(self, command, *, stderr):
        self.assertEqual(command[-1], self.paths[-1])
        if self.steps[-1] == "kit":
            return json.dumps(kit_report()).encode()
        if self.steps[-1] == "test":
            return json.dumps(app_report(widths.REQUIRED, PRIMARY, "iPhone 17")).encode()
        return json.dumps(self.secondary).encode()

    def test_kit_and_both_phones_share_only_job_local_compiler_caches(self):
        self.assertEqual(widths.run_kit(), 0)
        self.assertEqual(widths.main(), 0)
        self.assertEqual(self.steps, ["kit", *self.stages])
        self.assertEqual(len(set(self.paths)), 3)
        products = set()
        for command in self.commands.values():
            self.assertEqual(command[-4:], COMPILER_SETTINGS)
            products.add(command[command.index("-derivedDataPath") + 1])
        kit = Path("/private output/workspace/build/DerivedData/RealCoffeeKit")
        self.assertEqual(products, {kit, self.primary, self.derived})
        for path in [*products, *self.paths]:
            self.assertFalse(path.is_relative_to(RUNNER_TEMP))
        self.assertEqual(self.log.getvalue().count("xcodebuild test completed in 2.000s"), 2)

    def test_secondary_build_install_and_execution_use_the_same_fresh_products_once(self):
        self.assertEqual(widths.main(), 0)
        self.assertEqual(self.steps, self.stages)
        self.sleep.assert_called_once_with(5)
        self.assertEqual(self.commands["test"][1], "test")
        self.assertIn(self.primary, self.commands["test"])
        options = [
            "-project", "apple/RealCoffee.xcodeproj", "-scheme", "RealCoffeeiOS",
            "-destination", f"id={SECONDARY}", "-derivedDataPath", self.derived,
            "-jobs", "2", "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
            "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "180",
            "-configuration", "Debug", "-only-testing:RealCoffeeiOSUITests/iOSGeneratorStableLayoutTests",
        ]
        self.assertEqual(self.commands["build-for-testing"], [
            "xcodebuild", "build-for-testing", *options, "CODE_SIGNING_ALLOWED=NO", *COMPILER_SETTINGS,
        ])
        self.assertEqual(self.commands["test-without-building"], [
            "xcodebuild", "test-without-building", *options, "-resultBundlePath", self.paths[1],
            "CODE_SIGNING_ALLOWED=NO", *COMPILER_SETTINGS,
        ])
        for stage in self.stages[2:]:
            self.assertIn(f"{stage} completed in 2.000s", self.log.getvalue())

    def test_build_failure_blocks_even_a_valid_product(self):
        self.codes["build-for-testing"] = 65
        self.assertEqual(widths.main(), 65)
        self.assertEqual(self.steps, self.stages[:3])
        self.assertIn("xcodebuild exit 65", self.log.getvalue())

    def test_disabled_secondary_keeps_primary_error_without_preparing_products(self):
        self.codes["test"] = 65
        with patch.dict(os.environ, SECOND_WIDTH="false"):
            self.assertEqual(widths.main(), 65)
        self.assertEqual(self.steps, ["test"])
        self.sleep.assert_not_called()

    def test_failed_build_launch_preserves_primary_failure(self):
        self.codes = {"test": 74, "build-for-testing": OSError("private output")}
        self.assertEqual(widths.main(), 74)
        self.assertEqual(self.steps, self.stages[:3])
        self.assertIn("xcodebuild test completed in 2.000s", self.log.getvalue())
        self.assertIn("xcodebuild build-for-testing failed after 2.000s", self.log.getvalue())

    def test_successful_build_missing_the_app_cannot_install_the_primary_copy(self):
        self.plist = None
        self.assertEqual(widths.main(), 1)
        self.assertEqual(self.steps, self.stages[:3])

    def test_truncated_product_metadata_stops_before_install_without_a_traceback(self):
        self.plist = b'<?xml version="1.0"?><plist><dict><key>private output'
        self.assertEqual(widths.main(), 1)
        self.assertEqual(self.steps, self.stages[:3])

    def test_failed_install_never_launches_or_tests(self):
        self.codes["install"] = 7
        self.assertNotEqual(widths.main(), 0)
        self.assertEqual(self.steps, self.stages[:4])
        self.assertIn("exit 7", self.log.getvalue())
        self.sleep.assert_not_called()

    def test_install_timeout_keeps_the_primary_failure(self):
        self.codes = {"test": 65, "install": subprocess.TimeoutExpired("private output", 60)}
        self.assertEqual(widths.main(), 65)
        self.assertEqual(self.steps, self.stages[:4])
        self.assertIn("limit 60s", self.log.getvalue())

    def test_failed_launch_terminates_without_testing(self):
        self.codes["launch"] = 7
        self.assertNotEqual(widths.main(), 0)
        self.assertEqual(self.steps, self.stages[:6])
        self.sleep.assert_not_called()

    def test_failed_termination_prevents_testing(self):
        self.codes["terminate"] = 7
        self.assertNotEqual(widths.main(), 0)
        self.assertEqual(self.steps, self.stages[:6])

    def test_secondary_needs_a_fresh_result_even_after_successful_build(self):
        self.produce_result = False
        self.assertEqual(widths.main(), 1)
        self.assertEqual(self.steps, self.stages)
        self.assertIn("Missing test result", self.log.getvalue())

    def test_nonzero_secondary_exit_wins_over_valid_evidence(self):
        self.codes["test-without-building"] = 74
        self.assertEqual(widths.main(), 74)
        self.assertEqual(self.steps, self.stages)

    def test_secondary_results_must_identify_the_build_destination(self):
        self.secondary["devices"][0]["deviceId"] = PRIMARY
        self.assertEqual(widths.main(), 1)
        self.assertEqual(self.steps, self.stages)
        self.assertIn("Test device ID mismatch", self.log.getvalue())

    def test_secondary_success_cannot_override_a_primary_error(self):
        self.codes["test"] = 65
        self.assertEqual(widths.main(), 65)
        self.assertEqual(self.steps, self.stages)


class DestinationTests(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.log = io.StringIO()
        stack.enter_context(redirect_stdout(self.log))
        stack.enter_context(redirect_stderr(self.log))
        self.paths = []
        self.exit_code = 0
        self.data = None
        self.runner = {
            "PRIMARY": PRIMARY, "SECONDARY": SECONDARY, "SECOND_WIDTH": "false", "GITHUB_WORKSPACE": "/private output",
            "RUNNER_TEMP": RUNNER_TEMP,
        }
        stack.enter_context(patch.dict(os.environ, self.runner))
        self.build = stack.enter_context(patch.object(widths.subprocess, "run", side_effect=self.xcodebuild))
        self.collect = stack.enter_context(patch.object(widths.subprocess, "check_output", side_effect=self.evidence))
        self.activities = stack.enter_context(patch.object(widths, "test_activities", return_value=width_activity(402)))

    def tearDown(self):
        for path in self.paths:
            self.assertFalse(path.parent.exists())
            self.assertNotIn(str(path), self.log.getvalue())
        for value in (PRIMARY, SECONDARY, "private output", "status=secret"):
            self.assertNotIn(value, self.log.getvalue())

    def xcodebuild(self, command, *, stdout, stderr):
        self.assertEqual((stdout, stderr), (subprocess.PIPE, subprocess.STDOUT))
        result = command[command.index("-resultBundlePath") + 1]
        self.assertNotIn(result, self.paths)
        self.assertFalse(result.exists())
        self.assertEqual(result.parent.stat().st_mode & 0o077, 0)
        self.paths.append(result)
        result.mkdir()
        return subprocess.CompletedProcess(command, self.exit_code, stdout=b"private output status=secret")

    def evidence(self, command, *, stderr):
        self.assertEqual(command, [
            "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", self.paths[-1],
        ])
        self.assertIn(stderr, (subprocess.PIPE, subprocess.DEVNULL))
        self.assertTrue(self.paths[-1].is_dir())
        if isinstance(self.data, bytes):
            return self.data
        return json.dumps(self.data).encode()

    def kit(self, data):
        self.data = data
        return widths.dispatch(["kit"])

    def app(self, data, primary=True):
        self.data = data
        target = PRIMARY if primary else SECONDARY
        return widths.run(target, widths.REQUIRED, primary, widths.DERIVED_DATA)

    def test_endpoint_movements_distinguish_initial_hits_and_corrections_by_case(self):
        evidence = {
            widths.LENGTH_CASE: [
                "Generator length minimum drag moved exact",
                "Generator length maximum drag unchanged missed",
                "Generator length maximum correction moved exact",
            ],
            widths.PASSPHRASE_CASE: [
                "Generator passphrase minimum drag moved missed",
                "Generator passphrase minimum correction moved exact",
                "Generator passphrase maximum drag moved exact",
            ],
            widths.SLIDER_CASE: ["Generator slider minimum drag unchanged exact"],
            widths.PINNED_CASE: [],
        }

        def activities(_, case):
            nodes = [{"title": "Generator width 402 pt"}]
            if case == widths.LENGTH_CASE:
                nodes.append({"title": "Synthetic endpoint correction routing"})
            nodes.append({"title": "Test steps", "childActivities": [{"title": title} for title in evidence[case]]})
            return json.dumps(endpoint_activity_report(case, nodes, array=case == widths.LENGTH_CASE)).encode()

        self.activities.side_effect = activities
        self.assertEqual(self.app(app_report(widths.REQUIRED, PRIMARY, "iPhone 17")), (0, 402))
        lines = self.log.getvalue().splitlines()
        self.assertEqual(lines.count("Synthetic endpoint correction routing observed"), 1)
        prefixes = ("Generator length ", "Generator passphrase ", "Generator slider ")
        self.assertCountEqual(
            [line for line in lines if line.startswith(prefixes)],
            [title for titles in evidence.values() for title in titles],
        )

    def test_missed_maximum_correction_reports_movement_without_masking_failure(self):
        titles = [
            "Generator length maximum drag moved missed",
            "Generator length maximum correction unchanged missed",
        ]
        nodes = [{"title": title} for title in ["Generator width 402 pt", *titles]]
        report = json.dumps(endpoint_activity_report(widths.LENGTH_CASE, nodes)).encode()
        self.activities.side_effect = lambda _, case: report if case == widths.LENGTH_CASE else width_activity(402)
        data = app_report(widths.REQUIRED, PRIMARY, "iPhone 17", failed=widths.LENGTH_CASE)
        self.assertEqual(self.app(data), (1, 402))
        lines = self.log.getvalue().splitlines()
        self.assertIn(f"{widths.LENGTH_CASE} Failed", lines)
        self.assertEqual([line for line in lines if line.startswith("Generator length maximum ")], titles)

    def test_endpoint_diagnostics_reject_unscoped_malformed_and_ambiguous_evidence(self):
        drag = {"title": "Generator length maximum drag unchanged missed"}
        correction = {"title": "Generator length maximum correction moved exact"}
        synthetic = {"title": "Synthetic endpoint correction routing"}
        for label, nodes in (
            ("missing title", [{"message": drag["title"]}]),
            ("extra text", [{"title": drag["title"] + " private output"}]),
            ("numeric result", [{"title": "Generator length maximum drag moved 127"}]),
            ("unchanged maximum hit", [{"title": "Generator length maximum drag unchanged exact"}]),
            ("foreign phase", [{"title": "Generator passphrase minimum drag moved exact"}]),
            ("multiple drags", [drag, drag]),
            ("correction alone", [correction]),
            ("multiple corrections", [drag, correction, correction]),
            ("correction after hit", [{"title": "Generator length maximum drag moved exact"}, correction]),
            ("unchanged correction hit", [drag, {"title": "Generator length maximum correction unchanged exact"}]),
            ("multiple synthetic markers", [synthetic, synthetic]),
            ("synthetic extra text", [{"title": synthetic["title"] + " private output"}]),
        ):
            with self.subTest(label=label):
                report = endpoint_activity_report(widths.LENGTH_CASE, nodes)
                widths.report_endpoints(json.dumps(report).encode(), widths.LENGTH_CASE)
                self.assertEqual(self.log.getvalue(), "")
        widths.report_endpoints(drag["title"].encode(), widths.LENGTH_CASE)
        nodes = [synthetic, {"title": "Generator slider maximum drag moved exact"}]
        report = endpoint_activity_report(widths.SLIDER_CASE, nodes)
        widths.report_endpoints(json.dumps(report).encode(), widths.SLIDER_CASE)
        self.assertEqual(self.log.getvalue(), "")

    def test_endpoint_diagnostics_require_one_matching_run_and_drag_before_correction(self):
        case = widths.LENGTH_CASE
        drag = {"title": "Generator length maximum drag unchanged missed"}
        correction = {"title": "Generator length maximum correction moved exact"}
        synthetic = {"title": "Synthetic endpoint correction routing"}
        nodes = [drag, correction, synthetic]
        report = endpoint_activity_report(case, nodes)
        for label, invalid in (
            ("legacy array", nodes),
            ("missing case", {"testRuns": report["testRuns"]}),
            ("wrong case", endpoint_activity_report(widths.SLIDER_CASE, nodes)),
            ("no runs", dict(report, testRuns=[])),
            ("split runs", dict(report, testRuns=[{"activities": [drag]}, {"activities": [correction, synthetic]}])),
            ("repeated run", dict(report, testRuns=[report["testRuns"], report["testRuns"]])),
            ("malformed run", dict(report, testRuns=[nodes])),
            ("malformed activity list", endpoint_activity_report(case, drag)),
            ("malformed node", endpoint_activity_report(case, [*nodes, None])),
            ("malformed children", endpoint_activity_report(case, [*nodes, dict(drag, childActivities=correction)])),
            ("reversed siblings", endpoint_activity_report(case, [correction, drag])),
            ("reversed across levels", endpoint_activity_report(case, [
                {"title": "Test steps", "childActivities": [correction]}, drag,
            ], array=True)),
        ):
            with self.subTest(label=label):
                widths.report_endpoints(json.dumps(invalid).encode(), case)
                self.assertEqual(self.log.getvalue(), "")

    def test_endpoint_diagnostics_ignore_attachment_and_other_metadata_titles(self):
        case = widths.LENGTH_CASE
        drag = {"title": "Generator length maximum drag unchanged missed"}
        correction = {"title": "Generator length maximum correction moved exact"}
        nodes = [{
            "title": "Test steps",
            "attachments": [correction],
            "metadata": {"title": "Synthetic endpoint correction routing"},
        }]
        report = endpoint_activity_report(case, nodes)
        report["title"] = drag["title"]
        report["testRuns"]["title"] = drag["title"]
        report["activities"] = [drag, correction]
        widths.report_endpoints(json.dumps(report).encode(), case)
        self.assertEqual(self.log.getvalue(), "")
        nodes.append(drag)
        widths.report_endpoints(json.dumps(report).encode(), case)
        self.assertEqual(self.log.getvalue().splitlines(), [drag["title"]])

    def test_endpoint_diagnostics_reject_duplicate_keys_truncation_and_oversized_reports(self):
        case = widths.LENGTH_CASE
        nodes = [{"title": "Generator length maximum drag moved exact"}]
        report = json.dumps(endpoint_activity_report(case, nodes)).encode()
        for label, invalid in (
            ("duplicate case key", b'{"testIdentifier": null, ' + report[1:]),
            ("duplicate node key", report.replace(b'"title": ', b'"title": "Test steps", ', 1)),
            ("truncated report", report[:-1]),
            ("missing report", b""),
        ):
            with self.subTest(label=label):
                widths.report_endpoints(invalid, case)
                self.assertEqual(self.log.getvalue(), "")
        with patch.object(widths, "MAX_ENDPOINT_ACTIVITY_JSON", len(report) - 1):
            widths.report_endpoints(report, case)
        self.assertEqual(self.log.getvalue(), "")

    def test_endpoint_gestures_report_only_the_observed_actions_in_order(self):
        for case, marker, titles in (
            (widths.LENGTH_CASE, "Synthetic endpoint correction routing", [
                "Generator length minimum edge-drag unchanged missed",
                "Generator length minimum wide-drag moved exact",
                "Generator length maximum edge-drag moved missed",
                "Generator length maximum adjust-maximum moved exact",
            ]),
            (widths.PASSPHRASE_CASE, None, [
                "Generator passphrase minimum edge-drag moved missed",
                "Generator passphrase minimum wide-drag moved exact",
                "Generator passphrase maximum edge-drag unchanged missed",
                "Generator passphrase maximum adjust-maximum moved exact",
            ]),
            (widths.SLIDER_CASE, "Synthetic sweep minimum routing", [
                "Generator slider minimum adjust-minimum moved exact",
            ]),
            (widths.SLIDER_CASE, "Synthetic sweep minimum routing", [
                "Generator slider minimum adjust-minimum moved missed",
                "Generator slider minimum wide-drag moved exact",
            ]),
            (widths.SLIDER_CASE, None, [
                "Generator slider minimum drag unchanged missed",
                "Generator slider minimum correction moved exact",
            ]),
        ):
            with self.subTest(case=case, titles=titles), redirect_stdout(io.StringIO()) as log:
                nodes = [{"title": marker}] if marker else []
                if case == widths.LENGTH_CASE:
                    nodes.append({"title": "Generator length minimum 20ms"})
                nodes.append({"title": "Test steps", "childActivities": [{"title": title} for title in titles]})
                report = endpoint_activity_report(case, nodes, array=True)
                widths.report_endpoints(json.dumps(report).encode(), case)
                expected = [f"{marker} observed"] if marker else []
                self.assertEqual(log.getvalue().splitlines(), expected + titles)

    def test_length_wide_maximum_reports_the_actual_correction_and_preserves_failure(self):
        marker = "Synthetic endpoint correction routing"
        minimum = "Generator length minimum edge-drag moved exact"
        miss = "Generator length maximum edge-drag moved missed"
        for outcome in ("moved exact", "unchanged missed", "moved missed"):
            with self.subTest(outcome=outcome), redirect_stdout(io.StringIO()) as log:
                correction = f"Generator length maximum wide-drag {outcome}"
                titles = [minimum, miss, correction]
                nodes = [{"title": title} for title in ["Generator width 402 pt", marker, *titles]]
                report = json.dumps(endpoint_activity_report(widths.LENGTH_CASE, nodes)).encode()
                self.activities.side_effect = lambda _, case: report if case == widths.LENGTH_CASE else width_activity(402)
                failed = widths.LENGTH_CASE if outcome.endswith("missed") else None
                data = app_report(widths.REQUIRED, PRIMARY, "iPhone 17", failed=failed)
                self.assertEqual(self.app(data), (int(failed is not None), 402))
                lines = log.getvalue().splitlines()
                self.assertIn(f"{marker} observed", lines)
                self.assertEqual([line for line in lines if line.startswith("Generator length ")], titles)

    def test_wide_maximum_requires_a_scoped_moved_length_miss(self):
        marker = "Synthetic endpoint correction routing"
        miss = "Generator length maximum edge-drag moved missed"
        wide = "Generator length maximum wide-drag moved exact"
        for case, titles in (
            (widths.LENGTH_CASE, [marker, wide]),
            (widths.LENGTH_CASE, [marker, miss.replace("moved", "unchanged"), wide]),
            (widths.LENGTH_CASE, [marker, miss.replace("missed", "exact"), wide]),
            (widths.LENGTH_CASE, [marker, miss.replace("edge-drag", "drag"), wide]),
            (widths.LENGTH_CASE, [marker, miss, wide.replace("moved", "unchanged")]),
            (widths.LENGTH_CASE, [marker, miss, wide, wide]),
            (widths.LENGTH_CASE, [marker, miss, wide + " private output"]),
            (widths.PASSPHRASE_CASE, [title.replace("length", "passphrase") for title in (miss, wide)]),
        ):
            with self.subTest(case=case, titles=titles):
                nodes = [{"title": title} for title in titles]
                widths.report_endpoints(json.dumps(endpoint_activity_report(case, nodes)), case)
                self.assertEqual(self.log.getvalue(), "")

    def test_sweep_wide_drag_miss_keeps_failure_and_adjustment_checkpoint(self):
        titles = [
            "Generator slider minimum adjust-minimum unchanged missed",
            "Generator slider minimum wide-drag unchanged missed",
        ]
        activities = ["Generator width 402 pt", "Generator slider initial-adjustment 30ms", *titles]
        nodes = [{"title": title} for title in activities]
        report = json.dumps(endpoint_activity_report(widths.SLIDER_CASE, nodes)).encode()
        self.activities.side_effect = lambda _, case: report if case == widths.SLIDER_CASE else width_activity(402)
        data = app_report(widths.REQUIRED, PRIMARY, "iPhone 17", failed=widths.SLIDER_CASE)
        self.assertEqual(self.app(data), (1, 402))
        lines = self.log.getvalue().splitlines()
        self.assertIn(f"{widths.SLIDER_CASE} Failed", lines)
        self.assertIn("Slider phase initial-adjustment at 30ms from setup", lines)
        self.assertEqual([line for line in lines if line.startswith("Generator slider ")], titles)

    def test_endpoint_gestures_reject_mixed_routes_and_impossible_sequences_as_a_unit(self):
        marker = "Synthetic sweep minimum routing"
        miss = "Generator slider minimum adjust-minimum moved missed"
        hit = "Generator slider minimum adjust-minimum moved exact"
        wide = "Generator slider minimum wide-drag moved exact"
        legacy = "Generator slider minimum drag moved missed"
        minimum = "Generator length minimum edge-drag moved exact"
        maximum = "Generator length maximum edge-drag moved exact"
        for case, titles in (
            (widths.SLIDER_CASE, [marker, marker, hit]),
            (widths.SLIDER_CASE, [hit, marker]),
            (widths.SLIDER_CASE, [marker, legacy]),
            (widths.SLIDER_CASE, [miss, miss]),
            (widths.SLIDER_CASE, [wide, miss]),
            (widths.SLIDER_CASE, [hit, wide]),
            (widths.SLIDER_CASE, [miss, wide, wide]),
            (widths.SLIDER_CASE, [miss, wide.replace("moved", "unchanged")]),
            (widths.SLIDER_CASE, [miss, wide.replace("wide-drag", "correction")]),
            (widths.SLIDER_CASE, [miss, wide.replace("wide-drag", "adjust-maximum")]),
            (widths.SLIDER_CASE, [legacy, wide]),
            (widths.SLIDER_CASE, [miss, wide + " private output"]),
            (widths.SLIDER_CASE, [miss, wide.replace("exact", "9")]),
            (widths.SLIDER_CASE, [hit, minimum]),
            (widths.SLIDER_CASE, [hit, maximum.replace("length", "slider")]),
            (widths.LENGTH_CASE, [marker, minimum]),
            (widths.LENGTH_CASE, [maximum, minimum]),
            (widths.LENGTH_CASE, [minimum.replace("exact", "missed"), maximum]),
            (widths.LENGTH_CASE, [minimum, maximum.replace("edge-drag", "drag")]),
            (widths.LENGTH_CASE, [minimum, maximum.replace("moved", "unchanged")]),
            (widths.LENGTH_CASE, [
                minimum, maximum.replace("exact", "missed"), maximum.replace("edge-drag", "wide-drag"),
            ]),
            (widths.PASSPHRASE_CASE, [hit.replace("slider", "passphrase")]),
            (widths.PINNED_CASE, [hit]),
        ):
            with self.subTest(case=case, titles=titles):
                nodes = [{"title": title} for title in titles]
                widths.report_endpoints(json.dumps(endpoint_activity_report(case, nodes)), case)
                self.assertEqual(self.log.getvalue(), "")

    def test_sweep_gestures_require_matching_run_and_child_activity_identity(self):
        case = widths.SLIDER_CASE
        first = {"title": "Generator slider minimum adjust-minimum moved missed"}
        second = {"title": "Generator slider minimum wide-drag moved exact"}
        run = {"activities": [first, second]}
        for invalid in (
            dict(run, testIdentifier=widths.LENGTH_CASE),
            {"activities": [first, dict(second, testIdentifier=widths.LENGTH_CASE)]},
            {"activities": [{"title": "Test steps", "testIdentifier": widths.LENGTH_CASE, "childActivities": [first]}]},
            {"activities": [{"title": "Test steps", "childActivities": [second]}, first]},
        ):
            with self.subTest(run=invalid):
                report = {"testIdentifier": case, "testRuns": [invalid]}
                widths.report_endpoints(json.dumps(report), case)
                self.assertEqual(self.log.getvalue(), "")

    def test_mixed_sweep_gestures_do_not_change_passing_result_or_width(self):
        nodes = [
            {"title": "Generator width 440 pt"},
            {"title": "Generator slider minimum adjust-minimum moved exact"},
            {"title": "Generator slider minimum drag moved exact"},
        ]
        report = json.dumps(endpoint_activity_report(widths.SLIDER_CASE, nodes)).encode()
        self.activities.side_effect = lambda _, case: report if case == widths.SLIDER_CASE else width_activity(440)
        data = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
        self.assertEqual(self.app(data, primary=False), (0, 440))
        self.assertNotIn("Generator slider ", self.log.getvalue())

    def test_slider_failure_reports_correction_phases_without_claiming_success(self):
        records = (
            b"Generator width 402 pt\nGenerator slider controls 10ms tab tapped\n"
            b"Generator slider discover 20ms\nGenerator slider initial-drag 30ms\n"
            b"Generator slider measure 40ms\nGenerator slider correct 50ms\n"
            b"Generator slider taps 60ms\nGenerator slider remeasure 70ms\n"
            b"Generator slider minimum-ready 80ms\nGenerator slider drag-0 90ms\n"
            b"Generator slider drag-4 100ms\nGenerator slider drag-8 110ms\n"
            b"Generator slider complete 120ms private output\n"
        )
        self.activities.return_value = json.dumps([{"title": line} for line in records.decode().splitlines()]).encode()
        data = app_report(widths.REQUIRED, PRIMARY, "iPhone 17", failed=widths.SLIDER_CASE)
        self.assertEqual(self.app(data), (1, 402))
        lines = self.log.getvalue().splitlines()
        self.assertIn(f"{widths.SLIDER_CASE} Failed", lines)
        phases = [
            "controls", "discover", "initial-drag", "measure", "correct", "taps",
            "remeasure", "minimum-ready", "drag-0", "drag-4", "drag-8", "complete",
        ]
        self.assertEqual([line for line in lines if line.startswith("Slider phase")], [
            f"Slider phase {phase} at {index * 10}ms from setup" for index, phase in enumerate(phases, 1)
        ])

    def test_slider_no_correction_merges_and_deduplicates_private_sources(self):
        activities = b"Generator slider minimum-ready 99ms\nGenerator slider no-correction 98ms"
        output = b"Generator slider measure 97ms\nGenerator slider no-correction 98ms private output"
        widths.report_phases(activities, output, widths.SLIDER_CASE)
        self.assertEqual(self.log.getvalue().splitlines(), [
            "Slider phase measure at 97ms from setup",
            "Slider phase no-correction at 98ms from setup",
            "Slider phase minimum-ready at 99ms from setup",
        ])

    def test_slider_rejects_unknown_cross_case_and_malformed_phase_markers(self):
        activities = (
            b"Generator slider private output 1ms\nGenerator slider measure-value 2ms\n"
            b"Generator slider drag-1 3ms\nGenerator slider regenerate-1 4ms\n"
            b"Generator length correct 5ms\nGenerator passphrase controls 6ms\n"
        )
        output = (
            b"Generator slider initial-drag -7ms\nGenerator slider correct 1234567ms\n"
            b"Generator slider no-correction 9msprivate\nGenerator slider taps 10s\n"
            b"Generator slider remeasure status=secret\nGenerator slider discover \xffms\n"
        )
        widths.report_phases(activities, output, widths.SLIDER_CASE)
        self.assertEqual(self.log.getvalue(), "No slider phase timing recorded\n")

    def test_kit_uses_private_current_result_and_original_command(self):
        self.assertEqual(self.kit(kit_report()), 0)
        self.build.assert_called_once()
        self.collect.assert_called_once()
        self.assertEqual(self.build.call_args.args[0], [
            "xcodebuild", "test", "-scheme", "RealCoffeeKit",
            "-destination", f"platform=iOS Simulator,id={PRIMARY}",
            "-derivedDataPath", Path("/private output/build/DerivedData/RealCoffeeKit"),
            "-jobs", "2", "-parallel-testing-enabled", "NO",
            "-resultBundlePath", self.paths[0], "CODE_SIGNING_ALLOWED=NO", *COMPILER_SETTINGS,
        ])
        self.assertIn("RealCoffeeKitTests passed 1/6, live skipped 5", self.log.getvalue())
        self.assertIn("Verified test destination iPhone 17, iOS 26.5", self.log.getvalue())

    def test_compiler_paths_follow_the_current_runner_without_a_relative_fallback(self):
        for root in ("", "relative"):
            with self.subTest(root=root), patch.dict(os.environ, RUNNER_TEMP=root):
                self.assertEqual(self.kit(kit_report()), 1)
        self.build.assert_not_called()
        with patch.dict(os.environ, RUNNER_TEMP="/private output/other"):
            self.assertEqual(self.kit(kit_report()), 0)
        command = self.build.call_args.args[0]
        self.assertIn("COMPILATION_CACHE_CAS_PATH=/private output/other/RealCoffeeCompilationCache.noindex", command)
        self.assertIn("MODULE_CACHE_DIR=/private output/other/RealCoffeeModuleCache.noindex", command)

    def test_all_invocations_use_distinct_result_paths_and_exact_destinations(self):
        self.assertEqual(self.kit(kit_report()), 0)
        self.assertEqual(self.app(app_report(widths.REQUIRED, PRIMARY, "iPhone 17")), (0, 402))
        self.activities.return_value = width_activity(440)
        other = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
        self.assertEqual(self.app(other, primary=False), (0, 440))
        self.assertEqual(len(set(self.paths)), 3)
        self.assertEqual(self.collect.call_count, 3)
        self.assertIn("Verified test destination iPhone 17 Pro Max, iOS 26.5", self.log.getvalue())
        for build, target in zip(self.build.call_args_list[1:], [PRIMARY, SECONDARY]):
            command = build.args[0]
            self.assertEqual(command[command.index("-destination") + 1], f"id={target}")
            self.assertEqual(command[command.index("-test-timeouts-enabled") + 1], "YES")
            self.assertEqual(command[command.index("-default-test-execution-time-allowance") + 1], "120")
            self.assertEqual(command[command.index("-maximum-test-execution-time-allowance") + 1], "180")
            self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")
            self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
            filters = [flag for flag in command if str(flag).startswith("-only-testing:")]
            expected = [] if target == PRIMARY else [f"-only-testing:{widths.UI}/{widths.GENERATOR}"]
            self.assertEqual(filters, expected)

    def test_missing_result_never_falls_back_to_an_earlier_bundle(self):
        self.assertEqual(self.kit(kit_report()), 0)
        self.build.side_effect = None
        self.build.return_value = subprocess.CompletedProcess([], 0, stdout=b"private output")
        self.assertEqual(self.kit(kit_report()), 1)
        self.assertIn("Missing test result", self.log.getvalue())
        self.collect.assert_called_once()

    def test_result_tool_nonzero_or_launch_error_cannot_supply_valid_evidence(self):
        for failure in (subprocess.CalledProcessError(1, "private output", output=json.dumps(kit_report()).encode()),
                        OSError("private output"), subprocess.TimeoutExpired("private output", 1)):
            with self.subTest(failure=type(failure)):
                self.collect.side_effect = failure
                self.assertEqual(self.kit(kit_report()), 1)

    def test_malformed_or_truncated_result_is_never_a_pass(self):
        for data in (None, [], b"\xffprivate output", b"{}", b'{"devices":', b"null"):
            with self.subTest(data=data):
                self.assertEqual(self.kit(data), 1)

    def test_duplicate_devices_key_cannot_shadow_conflicting_result(self):
        result = json.dumps(kit_report()).replace("{", '{"devices": [], ', 1)
        self.assertEqual(self.kit(result.encode()), 1)

    def test_duplicate_identifier_field_is_rejected_before_matching(self):
        result = json.dumps(kit_report()).replace('"deviceId"', '"deviceId": "private output", "deviceId"')
        self.assertEqual(self.kit(result.encode()), 1)

    def test_missing_devices_even_with_passing_tests_fails(self):
        result = kit_report()
        del result["devices"]
        self.assertEqual(self.kit(result), 1)
        self.assertIn("Missing test destination", self.log.getvalue())

    def test_malformed_or_empty_devices_rejected(self):
        for devices in ([], None, {}, [None], [1], ["private output"], [{}]):
            with self.subTest(devices=devices):
                self.assertEqual(self.kit(dict(kit_report(), devices=devices)), 1)

    def test_multiple_destinations_including_duplicate_exact_matches_are_rejected(self):
        for extra in (destination(PRIMARY, "iPhone 17"), destination(SECONDARY, "iPhone 17 Pro Max")):
            with self.subTest(extra=extra):
                result = kit_report()
                result["devices"].append(extra)
                self.assertEqual(self.kit(result), 1)
                self.assertIn("Multiple test destinations", self.log.getvalue())

    def test_device_requires_all_identity_fields(self):
        for field in ("deviceId", "modelName", "osVersion", "deviceName"):
            with self.subTest(field=field):
                result = kit_report()
                del result["devices"][0][field]
                self.assertEqual(self.kit(result), 1)

    def test_wrong_uuid_or_noncanonical_device_id_fails_kit(self):
        for wrong in (SECONDARY, "booted", PRIMARY + "\n", PRIMARY.replace("-", ""), None):
            with self.subTest(value=wrong):
                result = kit_report()
                result["devices"][0]["deviceId"] = wrong
                self.assertEqual(self.kit(result), 1)

    def test_runtime_model_and_platform_are_checked_independently(self):
        for field, wrong, reason in (
            ("osVersion", "26.6", "Test runtime mismatch"),
            ("osVersion", 26.5, "Test runtime mismatch"),
            ("modelName", "iPhone 17 Pro Max", "Test model mismatch"),
            ("platform", "iOS", "Test platform mismatch"),
            ("deviceName", "", "Missing test device name"),
            ("deviceName", [], "Missing test device name"),
        ):
            with self.subTest(field=field, value=wrong):
                result = kit_report()
                result["devices"][0][field] = wrong
                start = self.log.tell()
                self.assertEqual(self.kit(result), 1)
                self.assertIn(reason, self.log.getvalue()[start:])

    def test_setup_only_cannot_substitute_for_executed_tests(self):
        for nodes in ([], None, {}, [{"nodeType": "Test Plan", "result": "Passed"}]):
            with self.subTest(nodes=nodes):
                self.assertEqual(self.kit(dict(kit_report(), testNodes=nodes)), 1)

    def test_kit_rejects_missing_or_duplicate_unit_bundle(self):
        for field, value in (("name", "private output"), ("nodeType", "UI test bundle"), ("children", [])):
            result = kit_report()
            result["testNodes"][0][field] = value
            self.assertEqual(self.kit(result), 1)
        self.assertEqual(self.kit(dict(kit_report(), testNodes=[kit_bundle(), kit_bundle()])), 1)
        self.assertIn("Missing or duplicate Kit bundle", self.log.getvalue())

    def test_live_skips_alone_never_count_as_kit_execution(self):
        result = kit_report()
        result["testNodes"][0]["children"].pop(0)
        self.assertEqual(self.kit(result), 1)

    def test_kit_requires_five_distinct_live_skips(self):
        self.assertEqual(len(widths.KIT_LIVE_CASES), 5)
        for duplicate in (True, False):
            result = kit_report()
            cases = result["testNodes"][0]["children"]
            cases.pop()
            if duplicate:
                cases.append(cases[-1])
            self.assertEqual(self.kit(result), 1)

    def test_a_live_case_cannot_also_supply_the_regular_kit_pass(self):
        result = kit_report()
        cases = result["testNodes"][0]["children"]
        cases[0]["nodeIdentifier"] = cases[1]["nodeIdentifier"]
        self.assertEqual(self.kit(result), 1)

    def test_skipped_failed_or_unclassified_ordinary_kit_case_fails(self):
        for status in ("Skipped", "Failed", "private output", None):
            result = kit_report()
            cases = result["testNodes"][0]["children"]
            cases.append({"nodeType": "Test Case", "nodeIdentifier": "private output", "result": status})
            self.assertEqual(self.kit(result), 1)

    def test_failed_xcodebuild_exit_survives_both_valid_and_missing_kit_evidence(self):
        self.exit_code = 65
        self.assertEqual(self.kit(kit_report()), 65)
        self.assertEqual(self.kit(None), 65)

    def test_cleanup_error_fails_kit_but_preserves_nonzero_build_status(self):
        original = tempfile.TemporaryDirectory.cleanup

        def fail(directory):
            original(directory)
            raise OSError("private output")

        with patch.object(tempfile.TemporaryDirectory, "cleanup", fail):
            self.assertEqual(self.kit(kit_report()), 1)
            self.exit_code = 74
            self.assertEqual(self.kit(kit_report()), 74)

    def test_primary_app_wrong_device_cannot_publish_measurements(self):
        result = app_report(widths.REQUIRED, PRIMARY, "iPhone 17")
        result["devices"][0]["deviceId"] = SECONDARY
        self.assertEqual(self.app(result), (1, None))
        self.activities.assert_not_called()
        self.assertIn("Test device ID mismatch", self.log.getvalue())
        self.assertNotIn("Generator width", self.log.getvalue())

    def test_secondary_requires_pro_max_even_with_correct_identifier(self):
        result = app_report(widths.REQUIRED, SECONDARY, "iPhone 17")
        self.assertEqual(self.app(result, primary=False), (1, None))
        self.activities.assert_not_called()

    def test_secondary_missing_device_preserves_failing_exit(self):
        self.exit_code = 65
        result = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
        result["devices"] = []
        self.assertEqual(self.app(result, primary=False), (65, None))

    def test_primary_only_job_never_attempts_secondary(self):
        self.data = app_report(widths.REQUIRED, PRIMARY, "iPhone 17")
        with patch.object(widths, "expected_cases", return_value=widths.REQUIRED):
            with patch.object(widths, "prepare_secondary") as transition:
                self.assertEqual(widths.main(), 0)
                transition.assert_not_called()
        self.build.assert_called_once()

    def test_each_primary_ui_case_must_run_once_without_skips(self):
        for fault in ("skip", "duplicate", "missing"):
            result = app_report(widths.REQUIRED, PRIMARY, "iPhone 17")
            cases = result["testNodes"][0]["children"]
            if fault == "skip":
                cases[0]["result"] = "Skipped"
            elif fault == "duplicate":
                cases.append(cases[0])
            else:
                cases.pop()
            self.assertEqual(self.app(result)[0], 1)

    def test_both_primary_unit_bundles_require_all_reported_cases_to_pass(self):
        for index in (1, 2):
            result = app_report(widths.REQUIRED, PRIMARY, "iPhone 17")
            result["testNodes"][index]["children"].append({"nodeType": "Test Case", "result": "Skipped"})
            self.assertEqual(self.app(result)[0], 1)

    def test_secondary_rejects_unit_cases_even_if_all_ui_tests_pass(self):
        result = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
        result["testNodes"].append(kit_bundle())
        self.assertEqual(self.app(result, primary=False)[0], 1)

    def test_secondary_requires_only_the_four_generator_cases_once_each(self):
        for fault in ("skip", "duplicate", "missing", "extra", "other bundle"):
            with self.subTest(fault=fault):
                result = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
                cases = result["testNodes"][0]["children"]
                if fault == "skip":
                    cases[0]["result"] = "Skipped"
                elif fault == "duplicate":
                    cases.append(cases[0])
                elif fault == "missing":
                    cases.pop()
                elif fault == "extra":
                    cases.append(dict(cases[0], nodeIdentifier="private output"))
                else:
                    result["testNodes"].append({"nodeType": "UI test bundle", "name": "other", "children": cases})
                self.assertEqual(self.app(result, primary=False)[0], 1)

    def test_secondary_rejects_a_failed_or_skipped_bundle_despite_four_passing_cases(self):
        for status in ("Skipped", "Failed"):
            with self.subTest(status=status):
                data = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
                data["testNodes"][0]["result"] = status
                self.assertEqual(self.app(data, primary=False)[0], 1)

    def test_missing_or_ambiguous_measured_width_fails_even_with_valid_identity(self):
        for data in (b"", b"Generator width 402 pt Generator width 440 pt"):
            self.activities.return_value = data
            self.assertEqual(self.app(app_report(widths.REQUIRED, PRIMARY, "iPhone 17"))[0], 1)

    def test_width_requires_a_single_exact_activity_for_each_case(self):
        title = "Generator width 440 pt"
        for invalid in (
            [{"message": title}],
            [{"title": "private output " + title}],
            [{"title": title + " private output"}],
            [{"title": title}, {"title": title}],
            [{"title": title}, {"title": "Generator width 402 pt"}],
            {"testIdentifier": "Other/testOther()", "activities": [{"title": title}]},
        ):
            with self.subTest(invalid=invalid):
                self.activities.side_effect = [width_activity(440)] * 3 + [json.dumps(invalid).encode()]
                result = app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max")
                self.assertEqual(self.app(result, primary=False), (1, None))

    def test_equal_measured_widths_fail_after_both_real_destinations_are_checked(self):
        reports = [
            app_report(widths.REQUIRED, PRIMARY, "iPhone 17"),
            app_report(widths.REQUIRED, SECONDARY, "iPhone 17 Pro Max"),
        ]
        self.collect.side_effect = [json.dumps(report).encode() for report in reports]
        with patch.dict(os.environ, SECOND_WIDTH="true"), patch.object(widths, "prepare_secondary"):
            with patch.object(widths, "expected_cases", return_value=widths.REQUIRED):
                self.assertEqual(widths.main(), 1)
        self.assertEqual(self.build.call_count, 2)
        self.assertIn("Expected different logical widths", self.log.getvalue())


class TwoPhoneReportTests(unittest.TestCase):
    method = "testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge"
    case = f"iOSFilterBarEdgeTests/{method}()"
    initial_native = "Filter native contact unknown drag unknown unplaced edge to "

    def results(self, cases, failed=None):
        if self.case in cases:
            data = app_report(cases, PRIMARY, "iPhone 17", failed=failed)
        else:
            data = app_report(cases, SECONDARY, "iPhone 17 Pro Max")
        return json.dumps(data).encode()

    def two_phones(self, output, primary, secondary, *, failed=True, motion=b"[]"):
        cases = widths.REQUIRED | {self.case}
        runner = {"PRIMARY": PRIMARY, "SECONDARY": SECONDARY, "SECOND_WIDTH": "true", "RUNNER_TEMP": RUNNER_TEMP}
        builds = [
            subprocess.CompletedProcess([], primary, stdout=output),
            subprocess.CompletedProcess([], secondary, stdout=b"private output"),
        ]
        results = [self.results(cases, self.case if failed else None), self.results(widths.REQUIRED)]
        activities = [motion] + [width_activity(402)] * 4 + [width_activity(440)] * 4

        def build(command, **kwargs):
            command[command.index("-resultBundlePath") + 1].mkdir()
            return builds.pop(0)

        log = io.StringIO()
        with ExitStack() as stack:
            stack.enter_context(redirect_stdout(log))
            stack.enter_context(redirect_stderr(log))
            stack.enter_context(patch.object(widths, "os", SimpleNamespace(environ=runner)))
            stack.enter_context(patch.object(widths, "expected_cases", return_value=cases))
            stack.enter_context(patch.object(widths, "prepare_secondary"))
            stack.enter_context(patch.object(widths.subprocess, "run", side_effect=build))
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
        self.motion = [line for line in lines if line.startswith("Filter motion")]
        self.pan = [line for line in lines if line.startswith("Filter pan")]
        self.native = [line for line in lines if line.startswith("Filter native")]
        self.finger = [line for line in lines if line.startswith("Filter finger")]
        return [line for line in lines if line.startswith("Filter diagnostic")]

    def test_returned_motion_cannot_override_final_displacement_failure(self):
        marker = "Filter motion returned reveal before-after"
        activities = json.dumps({"activities": [{"title": marker}]}).encode()
        target = f"-[RealCoffeeiOSUITests.iOSFilterBarEdgeTests {self.method}]"
        failure = f"iOSFilterBarEdgeTests.swift:114: error: {target} : XCTAssertLessThan failed"
        locations = self.two_phones(failure.encode(), 65, 0, motion=activities)
        self.assertEqual(locations, ["Filter diagnostic at iOSFilterBarEdgeTests.swift:114"])
        self.assertEqual(self.motion, [marker])

    def test_passing_filter_also_reports_its_own_motion(self):
        marker = "Filter motion departed reveal before"
        activities = json.dumps([{"title": marker}]).encode()
        self.two_phones(b"Filter motion stationary reveal unobserved", 0, 0, failed=False, motion=activities)
        self.assertEqual(self.motion, [marker])

    def test_missing_ambiguous_unrelated_and_noncanonical_output_stays_unknown(self):
        marker = "Filter motion stationary reveal during"
        for data in (
            b"", b"[]", b"private output", OSError("private output"),
            json.dumps({"message": marker}).encode(),
            json.dumps({"testIdentifier": "Other/testOther()", "activities": [{"title": marker}]}).encode(),
            json.dumps([{"title": marker}, {"title": marker}]).encode(),
            json.dumps({"title": marker + " private output"}).encode(),
            json.dumps({"title": "private output " + marker}).encode(),
            json.dumps({"title": "Filter motion inferred reveal before"}).encode(),
            json.dumps({"title": "Filter motion returned reveal during-before"}).encode(),
        ):
            with self.subTest(data=data):
                self.two_phones(marker.encode(), 65, 0, motion=data)
                self.assertEqual(self.motion, ["Filter motion unknown reveal unknown"])

    def test_bound_pan_reports_independently_on_pass_and_displacement_failure(self):
        motion = "Filter motion unknown reveal unplaced"
        for status in (0, 65):
            for final in ("armed", "recognized"):
                with self.subTest(status=status, final=final):
                    activities = [
                        {"title": motion},
                        {"title": f"Filter pan armed to {final}"},
                    ]
                    data = json.dumps({"testIdentifier": self.case, "activities": activities}).encode()
                    self.two_phones(b"private output", status, 0, failed=status != 0, motion=data)
                    self.assertEqual(self.motion, [motion])
                    self.assertEqual(self.pan, [f"Filter pan {final}"])

    def test_late_detached_or_previously_recognized_pan_stays_unavailable(self):
        for pair in ("unavailable to armed", "unavailable to recognized", "armed to unavailable",
                     "recognized to recognized", "recognized to armed"):
            with self.subTest(pair=pair):
                data = json.dumps([{"title": f"Filter pan {pair}"}]).encode()
                self.two_phones(b"", 65, 0, motion=data)
                self.assertEqual(self.pan, ["Filter pan unavailable"])

    def test_pan_binding_diagnostics_cannot_establish_recognition_or_a_missed_drag(self):
        cases = {
            "unbound to unbound": "unbound",
            "unbound to armed": "unbound at start",
            "unbound to recognized": "unbound at start",
            "invalidated to invalidated": "invalidated before drag",
            "armed to invalidated": "invalidated after start",
        }
        for status in (0, 65):
            for pair, reason in cases.items():
                with self.subTest(status=status, pair=pair):
                    data = json.dumps([{"title": f"Filter pan {pair}"}]).encode()
                    self.two_phones(b"", status, 0, failed=status != 0, motion=data)
                    self.assertEqual(self.pan, [f"Filter pan unavailable ({reason})"])

    def test_missing_ambiguous_unrelated_or_malformed_pan_stays_unavailable(self):
        marker = "Filter pan armed to recognized"
        record = {"title": marker}
        for data in (
            b"", b"[]", OSError("private output"), b'{"title":"Filter pan armed to recognized"',
            b'{"title":"private output","title":"Filter pan armed to recognized"}',
            json.dumps({"message": marker}).encode(),
            json.dumps({"testIdentifier": "Other/testOther()", "activities": [record]}).encode(),
            json.dumps([record, record]).encode(),
            json.dumps([record, {"title": "Filter pan armed to armed"}]).encode(),
            json.dumps([record, {"title": "Filter pan private output"}]).encode(),
            json.dumps([{"title": "private output " + marker}]).encode(),
            json.dumps([{"title": marker + " private output"}]).encode(),
            json.dumps([{"title": "Filter pan armed to inferred"}]).encode(),
            json.dumps([{"title": "Filter pan invalidated to recognized"}]).encode(),
            json.dumps([{"title": "Filter pan armed to invalidated private output"}]).encode(),
            json.dumps([record, {"title": "Filter pan unbound to recognized"}]).encode(),
        ):
            with self.subTest(data=data):
                self.two_phones(marker.encode(), 65, 0, motion=data)
                self.assertEqual(self.pan, ["Filter pan unavailable"])

    def test_native_contact_is_independent_of_swiftui_and_recognition(self):
        motion = "Filter motion unknown reveal unplaced"
        for final, native in (
            ("armed", "contact unknown drag unknown unplaced departed"),
            ("armed", "contact seen drag unknown before edge after edge"),
            ("recognized", "contact unknown drag seen unplaced returned"),
            ("recognized", "contact seen drag seen before returned after unknown"),
            ("recognized", "contact seen drag seen before edge after departed"),
            ("recognized", "contact seen drag seen before departed after returned"),
            ("recognized", "contact seen drag seen before redeparted after redeparted"),
        ):
            for status in (0, 65):
                with self.subTest(final=final, native=native, status=status):
                    activities = [
                        {"title": motion},
                        {"title": f"Filter pan armed to {final}"},
                        {"title": self.initial_native + native},
                    ]
                    data = json.dumps({"testIdentifier": self.case, "activities": activities}).encode()
                    self.two_phones(b"private output", status, 0, failed=status != 0, motion=data)
                    self.assertEqual(self.motion, [motion])
                    self.assertEqual(self.pan, [f"Filter pan {final}"])
                    self.assertEqual(self.native, [f"Filter native {native}"])

    def test_unbound_native_readings_cannot_establish_contact(self):
        marker = {"title": self.initial_native + "contact seen drag seen before edge after departed"}
        for records in (
            [marker],
            [marker, {"title": "Filter pan unbound to recognized"}],
            [marker, {"title": "Filter pan armed to invalidated"}],
            [marker, {"title": "Filter pan armed to armed"}, {"title": "Filter pan armed to recognized"}],
        ):
            with self.subTest(records=records):
                self.two_phones(b"", 65, 0, motion=json.dumps(records).encode())
                self.assertEqual(self.native, ["Filter native unknown"])

    def test_native_samples_need_a_continuous_precontact_baseline(self):
        final = "contact seen drag seen before returned after departed"
        for initial in (
            "unknown", "contact unknown drag unknown unplaced departed",
            "contact seen drag unknown before edge after edge",
            "contact unknown drag seen unplaced returned",
            "contact unknown drag unknown unplaced returned",
        ):
            with self.subTest(initial=initial):
                records = [
                    {"title": "Filter pan armed to recognized"},
                    {"title": f"Filter native {initial} to {final}"},
                ]
                self.two_phones(b"", 65, 0, motion=json.dumps(records).encode())
                if initial == "contact unknown drag unknown unplaced returned":
                    self.assertEqual(self.native, [f"Filter native {final}"])
                else:
                    self.assertEqual(self.native, ["Filter native unknown"])

    def test_native_reports_reject_missing_duplicate_unrelated_or_untrusted_activity(self):
        native = self.initial_native + "contact seen drag seen before edge after returned"
        pan = {"title": "Filter pan armed to recognized"}
        item = {"title": native}
        for data in (
            b"", OSError("private output"), b'{"title":"Filter native ',
            json.dumps({"testIdentifier": "Other/testOther()", "activities": [pan, item]}).encode(),
            b'[{"title":"Filter pan armed to recognized"},{"title":"private output","title":"' + native.encode() + b'"}]',
        ):
            with self.subTest(data=data):
                self.two_phones(native.encode(), 65, 0, motion=data)
                self.assertEqual(self.native, ["Filter native unknown"])
        for extra in (
            [], [item, item], [item, {"title": "Filter native private output"}],
            [{"message": native}], [{"title": "private output " + native}],
            [{"title": native + " private output"}], [{"title": native + "\n"}],
            [{"title": native.replace("seen", "absent")}],
            [{"title": native.replace("before edge", "before unknown")}],
            [{"title": native.replace("contact seen", "contact unknown")}],
            [{"title": native.replace("unplaced edge", "unplaced returned")}],
            [{"title": native.replace(self.initial_native, "Filter native ")}],
            [{"title": native.replace("after returned", "after inferred")}],
        ):
            with self.subTest(extra=extra):
                data = json.dumps([pan, {"title": "Filter motion departed reveal before"}, *extra]).encode()
                self.two_phones(native.encode(), 0, 74, failed=False, motion=data)
                self.assertEqual(self.motion, ["Filter motion departed reveal before"])
                self.assertEqual(self.pan, ["Filter pan recognized"])
                self.assertEqual(self.native, ["Filter native unknown"])

    def test_finger_and_post_contact_reveal_are_independent_of_recognition_and_verdict(self):
        for exit_code, pan, native in (
            (0, "recognized", "contact seen drag seen before edge after departed"),
            (65, "armed", "contact seen drag unknown before edge after edge"),
        ):
            for travel, reveal in (
                ("left", "seen"), ("unknown", "seen"), ("left", "unobserved"), ("unknown", "unobserved"),
            ):
                with self.subTest(exit_code=exit_code, travel=travel, reveal=reveal):
                    finger = f"Filter finger {travel} reveal after contact {reveal}"
                    nodes = [
                        {"title": "Filter motion unknown reveal unplaced"},
                        {"title": f"Filter pan armed to {pan}"},
                        {"title": self.initial_native + native},
                        {"title": "Test steps", "childActivities": [{"title": finger}]},
                    ]
                    report = endpoint_activity_report(self.case, nodes, array=exit_code == 0)
                    self.two_phones(b"", exit_code, 0, failed=exit_code != 0, motion=json.dumps(report).encode())
                    self.assertEqual(self.motion, ["Filter motion unknown reveal unplaced"])
                    self.assertEqual(self.pan, [f"Filter pan {pan}"])
                    self.assertEqual(self.native, [f"Filter native {native}"])
                    self.assertEqual(self.finger, [finger])

    def test_incomplete_or_ambiguous_finger_evidence_preserves_independent_readings(self):
        marker = "Filter finger left reveal after contact seen"
        item = {"title": marker}
        native = "contact seen drag unknown before edge after edge"
        common = [
            {"title": "Filter motion unknown reveal unplaced"},
            {"title": "Filter pan armed to armed"},
            {"title": self.initial_native + native},
        ]
        for extra in (
            [], [item, item], [item, {"title": "Filter finger private output"}],
            [{"title": "Test steps", "attachments": [item]}], [{"message": marker}],
            [{"title": "private output " + marker}], [{"title": marker + " private output"}],
            [{"title": marker + "\n"}], [{"title": marker.replace("left", "right")}],
            [{"title": marker.replace("seen", "absent")}], [{"title": marker.replace("seen", "unknown")}],
        ):
            with self.subTest(extra=extra):
                report = endpoint_activity_report(self.case, [*common, *extra])
                self.two_phones(marker.encode(), 0, 74, failed=False, motion=json.dumps(report).encode())
                self.assertEqual(self.motion, ["Filter motion unknown reveal unplaced"])
                self.assertEqual(self.pan, ["Filter pan armed"])
                self.assertEqual(self.native, [f"Filter native {native}"])
                self.assertEqual(self.finger, ["Filter finger unknown reveal after contact unknown"])

    def test_finger_evidence_requires_one_scoped_run_with_bound_native_contact(self):
        marker = "Filter finger left reveal after contact seen"
        finger = {"title": marker}
        pan = {"title": "Filter pan armed to recognized"}
        native = {"title": self.initial_native + "contact seen drag seen before edge after departed"}
        no_contact = {"title": self.initial_native + "contact unknown drag seen unplaced edge"}
        nodes = [pan, native, finger]
        report = endpoint_activity_report(self.case, nodes)
        for invalid in (
            nodes, {"testRuns": report["testRuns"]}, endpoint_activity_report("Other/testOther()", nodes),
            dict(report, testRuns=[{"activities": [pan, native]}, {"activities": [finger]}]),
            dict(report, testRuns=[report["testRuns"], report["testRuns"]]),
            endpoint_activity_report(self.case, [pan, native, dict(finger, testIdentifier="Other/testOther()")]),
            endpoint_activity_report(self.case, [pan, native, dict(finger, childActivities={})]),
            endpoint_activity_report(self.case, [pan, finger]),
            endpoint_activity_report(self.case, [native, finger]),
            endpoint_activity_report(self.case, [pan, native, native, finger]),
            endpoint_activity_report(self.case, [pan, native, pan, finger]),
            endpoint_activity_report(self.case, [pan, no_contact, finger]),
            endpoint_activity_report(self.case, [{"title": "Filter pan armed to invalidated"}, native, finger]),
            dict(endpoint_activity_report(self.case, [finger]), metadata=[pan, native]),
        ):
            with self.subTest(invalid=invalid):
                self.two_phones(marker.encode(), 65, 0, motion=json.dumps(invalid).encode())
                self.assertEqual(self.finger, ["Filter finger unknown reveal after contact unknown"])
        encoded = json.dumps(report).encode()
        for data in (b"", encoded[:-1], encoded.replace(b'"title":', b'"title":"private output","title":')):
            self.two_phones(marker.encode(), 65, 0, motion=data)
            self.assertEqual(self.finger, ["Filter finger unknown reveal after contact unknown"])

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
