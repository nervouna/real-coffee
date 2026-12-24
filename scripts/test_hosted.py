import base64
import hashlib
import io
import json
import os
import struct
import subprocess
import tempfile
import unittest
import zlib
from copy import deepcopy
from pathlib import Path
from unittest.mock import call, patch

import generator_capture as capture
import generator_widths as widths
import hosted
import hosted_apple as apple


class RevisionEventTests(unittest.TestCase):
    commit = "a" * 40
    main = "refs/heads/main"

    def setUp(self):
        self.event = {"ref": self.main, "after": self.commit}
        self.env = {
            "GITHUB_EVENT_PATH": "event.json",
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_SHA": self.commit,
            "GITHUB_REF": self.main,
            "GITHUB_RUN_ID": "1",
            "GITHUB_RUN_ATTEMPT": "1",
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
        }

    def revision(self, *responses):
        with (
            patch.dict(os.environ, self.env),
            patch("hosted.report"),
            patch.object(Path, "read_text", return_value=json.dumps(self.event)),
            patch("hosted.git", side_effect=[self.commit, "tree", *responses]) as git,
        ):
            hosted.revision()
        return git

    def test_main_must_still_match_after_testing(self):
        git = self.revision(f"{self.commit}\t{self.main}")
        git.assert_called_with("ls-remote", "--refs", "origin", self.main)
        with self.assertRaises(ValueError):
            self.revision(f"{'b' * 40}\t{self.main}")

    def test_missing_unexpected_or_duplicate_remote_ref_fails(self):
        matching = f"{self.commit}\t{self.main}"
        for result in ("", f"{self.commit}\trefs/heads/other", f"{matching}\n{matching}"):
            with self.subTest(result=result), self.assertRaises(ValueError):
                self.revision(result)

    def test_remote_lookup_failure_fails_the_job(self):
        with self.assertRaises(subprocess.CalledProcessError):
            self.revision(subprocess.CalledProcessError(128, "git"))
        with self.assertRaises(subprocess.TimeoutExpired):
            self.revision(subprocess.TimeoutExpired("git", 60))

    def test_push_event_and_checkout_must_agree_on_main(self):
        for source, key, value in (
            (self.event, "after", "b" * 40),
            (self.env, "GITHUB_SHA", "b" * 40),
            (self.event, "ref", "refs/heads/other"),
            (self.env, "GITHUB_REF", "refs/heads/other"),
        ):
            with self.subTest(key=key), patch.dict(source, {key: value}), self.assertRaises(ValueError):
                self.revision(f"{self.commit}\t{self.main}")

    def test_pull_request_requires_ordered_parents_and_all_current_refs(self):
        base = "b" * 40
        head = "c" * 40
        self.env.update(GITHUB_EVENT_NAME="pull_request", GITHUB_REF="refs/pull/17/merge")
        self.event = {
            "number": 17,
            "pull_request": {"base": {"sha": base, "ref": "main"}, "head": {"sha": head}},
        }
        parents = f"parent {base}\nparent {head}"
        refs = f"{head}\trefs/pull/17/head\n{self.commit}\trefs/pull/17/merge\n{base}\t{self.main}"
        git = self.revision(parents, refs)
        git.assert_called_with("ls-remote", "--refs", "origin", "refs/pull/17/head", "refs/pull/17/merge", self.main)
        with self.assertRaises(ValueError):
            self.revision(f"parent {head}\nparent {base}", refs)
        for sha in (base, head, self.commit):
            with self.subTest(sha=sha), self.assertRaises(ValueError):
                self.revision(parents, refs.replace(sha, "d" * 40))


class RevisionTests(unittest.TestCase):
    def test_changes_during_testing_invalidate_the_checkout(self):
        refs = {"refs/heads/main": "base", "refs/pull/17/head": "head", "refs/pull/17/merge": "merge"}
        hosted.require_current(refs, refs)
        for name in refs:
            with self.subTest(name=name), self.assertRaises(ValueError):
                hosted.require_current(refs, {**refs, name: "later"})
        with self.assertRaises(ValueError):
            hosted.require_current(refs, {})

    def test_missing_results_never_pass(self):
        for kind in ("rust", "extension", "python", "kit", "signatures"):
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                hosted.counts(kind, "")
        with self.assertRaises(ValueError):
            hosted.counts("signatures", "Ran 3 tests in 1s\nOK (skipped=3)")

    def test_hosted_reporters_preserve_counts_and_omit_test_values(self):
        cargo = (
            "\x1b[92m Running\x1b[0m unittests src/lib.rs (target/debug/build/rc-ffi/hash/out/rc_ffi-123abc)\n"
            "test ffi::range ... ok\n"
            "test result: ok. 1 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.00s\n"
        )
        node = "✔ private value (0.5ms)\nℹ tests 3\nℹ pass 2\nℹ skipped 1\n"
        kit = "✔ Test sample() passed after 0.1 seconds.\n➜ Test live() skipped.\n✔ Test run with 1 tests in 1 suites passed after 0.1 seconds."
        self.assertEqual(hosted.counts("rust", cargo), (1, 1))
        self.assertEqual(hosted.counts("extension", node), (2, 1))
        self.assertEqual(hosted.counts("kit", kit), (1, 1))
        with patch("sys.stdout", new_callable=io.StringIO) as output:
            hosted.log_cases("extension", node)
            hosted.log_cases("rust", cargo)
            self.assertNotIn("private value", output.getvalue())
            self.assertIn("ffi::range", output.getvalue())

    def test_missing_ffi_cannot_hide_behind_green_core_tests(self):
        output = (
            "\x1b[92m Running\x1b[0m unittests src/lib.rs (target/debug/deps/rc_core-123abc)\n"
            "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n"
        )
        with patch("hosted.subprocess.run") as run, patch("hosted.report"):
            run.return_value.returncode = 0
            run.return_value.stdout = output
            self.assertEqual(hosted.run_suite("rust", ["cargo", "test", "-p", "rc-core"]), 0)
            with self.assertRaises(ValueError):
                hosted.run_suite("rust", ["cargo", "test", "--workspace"])

    def test_failure_never_echoes_test_output_or_becomes_success(self):
        output = io.StringIO()
        with patch("hosted.subprocess.run") as run, patch("hosted.report", output.write):
            run.return_value.returncode = 124
            run.return_value.stdout = "private value\nRan 3 tests in 1s\nOK"
            self.assertEqual(hosted.run_suite("python", ["synthetic"]), 124)
        self.assertNotIn("private value", output.getvalue())


LIVE_CASES = (
    "VaultStoreLiveTests/signsInSyncsAndListsTheSeededLogin()",
    "VaultStoreLiveTests/wrongMasterPasswordFailsAndLeavesTheStoreSignedOut()",
    "VaultStoreLiveWriteTests/lockHidesItemsAndPasswordUnlockRestoresThem()",
    "VaultStoreLiveWriteTests/createdItemReachesTheServer()",
    "VaultStoreLiveWriteTests/signOutClearsTheStoreAndTheKeychain()",
)


READ_SKIP = "Live vault configuration unavailable"
WRITE_SKIP = "Live write configuration unavailable"


class MacKitTests(unittest.TestCase):
    def collect(self, output):
        with (
            patch("hosted.subprocess.run") as run,
            patch("hosted.report") as report,
            patch("sys.stdout", new_callable=io.StringIO),
        ):
            run.return_value.returncode = 0
            run.return_value.stdout = output
            self.assertEqual(hosted.run_suite("kit", ["swift", "test"]), 0)
        return report

    def result(self, live=LIVE_CASES, passed=("sample()",)):
        lines = [f"✔ Test {name} passed after 0.1 seconds." for name in passed]
        for case in live:
            name = case.split("/")[-1]
            lines.append(f"➜ Test {name} skipped.")
        total = len(passed) + len(live)
        lines.append(f"✔ Test run with {total} tests in 3 suites passed after 0.1 seconds.")
        return "\n".join(lines)

    def test_live_skips_contribute_to_the_swift_testing_total(self):
        self.collect(self.result()).assert_called_once_with("swift test passed 1, skipped 5")
        report = self.collect(self.result(passed=("one()", "two(_:)")))
        report.assert_called_once_with("swift test passed 2, skipped 5")

    def test_mac_kit_accepts_only_matching_explicit_live_reasons(self):
        output = self.result()
        for case in LIVE_CASES:
            method = case.split("/")[-1]
            reason = READ_SKIP if case.startswith("VaultStoreLiveTests/") else WRITE_SKIP
            output = output.replace(f"{method} skipped.", f'{method} skipped: "{reason}"')
        self.collect(output)
        for invalid in (WRITE_SKIP, "private", READ_SKIP + " private"):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                self.collect(output.replace(READ_SKIP, invalid))

    def test_mac_kit_requires_each_live_skip_exactly_once(self):
        for live in (
            (), LIVE_CASES[:-1], LIVE_CASES + LIVE_CASES[:1],
            LIVE_CASES[:-1] + LIVE_CASES[:1], LIVE_CASES[:-1] + ("other()",),
            LIVE_CASES + ("other()",),
        ):
            with self.subTest(live=live), self.assertRaises(ValueError):
                self.collect(self.result(live))

    def test_mac_kit_rejects_inconsistent_or_contradictory_results(self):
        output = self.result()
        for invalid in (
            output.replace("6 tests", "1 tests"),
            output.replace("6 tests", "7 tests"),
            output + "\n" + output.splitlines()[-1],
            output + "\nTest sample() failed after 0.1 seconds.",
            output + "\nTest sample() recorded an issue at Sample.swift:1.",
            output + "\nSuite Sample failed after 0.1 seconds.",
            output + "\nTest run with 6 tests in 3 suites failed after 0.1 seconds.",
            self.result(passed=("signsInSyncsAndListsTheSeededLogin()",)),
            self.result(passed=()),
        ):
            with self.subTest(output=invalid), self.assertRaises(ValueError):
                self.collect(invalid)


def bundle(name, *cases):
    return {
        "nodeType": "Unit test bundle",
        "name": name,
        "children": [
            {"nodeType": "Test Case", "nodeIdentifier": case, "result": "Passed"}
            for case in cases
        ],
    }


class ResultTests(unittest.TestCase):
    primary = "11111111-1111-1111-1111-111111111111"
    secondary = "22222222-2222-2222-2222-222222222222"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.outputs = Path(directory.name) / "outputs"
        environment = patch.dict(
            os.environ, GITHUB_OUTPUT=str(self.outputs), GITHUB_RUN_ID="1234", GITHUB_RUN_ATTEMPT="2",
            GITHUB_SHA="a" * 40,
        )
        environment.start()
        self.addCleanup(environment.stop)
        self.output = io.StringIO()
        report = patch("hosted_apple.report", self.output.write)
        report.start()
        self.addCleanup(report.stop)
        self.ui = apple.ui_cases()
        self.tests = [
            bundle("RealCoffeeiOSTests", "App/testOne()"),
            bundle("RealCoffeeiOSAutoFillTests", "AutoFill/testOne()"),
            bundle("RealCoffeeiOSUITests", *sorted(self.ui)),
        ]
        self.tests[-1]["nodeType"] = "UI test bundle"
        self.mac = [
            bundle("RealCoffeeAppTests", *sorted(apple.WINDOW_CASES)),
            bundle("RealCoffeeAutoFillTests", "AutoFill/testOne()"),
        ]

    def test_class_members_cannot_rename_the_hosted_suite(self):
        source = self.outputs.parent / "Suites.swift"
        source.write_text("""@MainActor final class iOSGeneratorStableLayoutTests: XCTestCase {
    override class func setUp() {}
    func testLengthSectionStaysPutFromTheShortestToTheLongestPassword() {}
    class var enabled: Bool { true }
    func testPassphraseControlsStayPutAcrossRegenerations() {}
    private final class Helper {}
    func testSliderPositionHoldsWhileTheSliderIsDragged() {}
}
final class iOSFilterBarEdgeTests: XCTestCase {
    func testFilter() {}
}
public class iOSItemDetailTapTests: XCTestCase {
    func testDetail() {}
}
private extension iOSSelectedChipVisibleTests {
    class func prepare() {}
    func testChip() {}
}
""")
        with patch.object(Path, "rglob", return_value=[source]):
            expected = widths.REQUIRED | {
                "iOSFilterBarEdgeTests/testFilter()",
                "iOSItemDetailTapTests/testDetail()",
                "iOSSelectedChipVisibleTests/testChip()",
            }
            self.assertEqual(apple.ui_cases(), expected)
            self.assertEqual(widths.expected_cases(), expected)
        self.assertEqual(self.ui, widths.expected_cases())

    def test_hosted_requires_all_four_ui_suites(self):
        source = self.outputs.parent / "Incomplete.swift"
        source.write_text("final class Other: XCTestCase { func testOne() {} }")
        with patch.object(Path, "rglob", return_value=[source]):
            with self.assertRaisesRegex(apple.EvidenceError, "Missing required UI class"):
                apple.ui_cases()

    def check_review(self, status, eligible):
        self.outputs.write_text("")
        code = apple.finish("RealCoffeeiOS", Path("synthetic"), status, nodes=self.tests)
        self.assertEqual(code, status or int(not eligible))
        self.assertEqual(self.outputs.read_text(), "review=true\n" if eligible else "")

    def test_review_survives_only_unrelated_ui_failures_and_preserves_status(self):
        self.check_review(0, True)
        self.check_review(65, False)
        timeouts = {
            "iOSGeneratorStableLayoutTests/testLengthSectionStaysPutFromTheShortestToTheLongestPassword()",
            "iOSSelectedChipVisibleTests/testSelectedChipStaysOnScreenAfterScrollingTheListFarEnoughToReleaseTheBarAndBack()",
        }
        for case in self.tests[-1]["children"]:
            if case["nodeIdentifier"] not in timeouts:
                continue
            case.update(result="Failed", children=[
                {"nodeType": "Failure Message", "name": "Exceeded execution time allowance private"},
            ])
        self.check_review(65, True)
        self.assertIn("xcodebuild exit 65", self.output.getvalue())
        self.assertIn("failure=timeout", self.output.getvalue())
        self.assertNotIn("private", self.output.getvalue())
        self.check_review(0, False)
        self.check_review(124, False)

    def make_result(self, command, nodes, *, phone=None, model="iPhone 17"):
        result = command[command.index("-resultBundlePath") + 1]
        self.assertFalse(result.exists())
        self.assertEqual(result.parent.stat().st_mode & 0o077, 0)
        result.mkdir()
        device = {
            "deviceId": phone or self.primary, "deviceName": "private",
            "modelName": model, "osVersion": "26.5", "platform": "iOS Simulator",
        }
        return json.dumps({"devices": [device], "testNodes": nodes}).encode()

    def check_primary_command(self, command, *, default_allowance):
        self.assertEqual(command[:5], [apple.ROOT / "scripts/deadline", "1800", "--", "xcodebuild", "test"])
        self.assertFalse(any(str(arg).startswith("-only-testing:") for arg in command))
        self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")
        self.assertEqual(command[command.index("-jobs") + 1], "2")
        self.assertEqual(command[command.index("-default-test-execution-time-allowance") + 1], default_allowance)
        self.assertEqual(command[command.index("-maximum-test-execution-time-allowance") + 1], "180")
        self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertIn("COMPILATION_CACHE_ENABLE_CACHING=YES", command)
        self.assertIn("COMPILER_INDEX_STORE_ENABLE=NO", command)

    def test_primary_shares_one_private_result_and_retains_filtered_review(self):
        generator = next(case for case in self.tests[-1]["children"] if case["nodeIdentifier"] in widths.REQUIRED)
        for code, valid, expected in ((0, True, 0), (65, False, 65), (0, False, 1)):
            generator["result"] = "Failed" if code else "Passed"
            self.outputs.write_text("")
            with (
                self.subTest(code=code, valid=valid),
                tempfile.TemporaryDirectory() as directory,
                patch.dict(os.environ, RUNNER_TEMP=directory, PRIMARY=self.primary, SECOND_WIDTH="false"),
                patch("generator_widths.report", return_value=(valid, 402)) as report,
                patch("subprocess.run") as commands,
            ):
                result = apple.primary_result()

                def execute(command, **options):
                    if "xcodebuild" in command:
                        self.check_primary_command(command, default_allowance="120")
                        self.assertEqual(command[command.index("-resultBundlePath") + 1], result)
                        self.assertIn(f"id={self.primary}", command)
                        data = self.make_result(command, self.tests)
                        commands.return_value = subprocess.CompletedProcess([], 0, data)
                        return subprocess.CompletedProcess([], code, b"private")
                    self.assertEqual(command, ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result])
                    return commands.return_value

                commands.side_effect = execute
                self.assertEqual(widths.dispatch(["--hosted"]), expected)
                self.assertEqual(commands.call_count, 2)
                self.assertTrue(result.is_dir())
                report.assert_called_once_with(result, self.tests, self.ui, True, b"private")
                self.assertEqual(set(self.outputs.read_text().splitlines()), {"review=true", "width=402"})
                with patch("hosted_apple.captures") as captures:
                    self.assertEqual(apple.review(apple.primary_result()), 0)
                    captures.assert_called_once_with(result)
        self.assertNotIn("private", self.output.getvalue())

    def test_ios_review_never_falls_back_to_unverified_nodes(self):
        self.outputs.write_text("")
        with patch("subprocess.run") as command:
            for scheme in ("RealCoffeeKit", "RealCoffeeiOS"):
                for code in (0, 65):
                    self.assertEqual(apple.finish(scheme, Path("synthetic"), code), code or 1)
            command.assert_not_called()
        self.assertEqual(self.outputs.read_text(), "")

    def test_hosted_generator_failures_on_either_phone_keep_one_primary_review(self):
        secondary = bundle(widths.UI, *sorted(widths.REQUIRED))
        secondary["nodeType"] = "UI test bundle"
        generator = next(case for case in self.tests[-1]["children"] if case["nodeIdentifier"] in widths.REQUIRED)
        for first, other in ((0, 0), (65, 0), (0, 65), (65, 74)):
            generator["result"] = "Failed" if first else "Passed"
            secondary["children"][0]["result"] = "Failed" if other else "Passed"
            self.outputs.write_text("")
            with (
                self.subTest(primary=first, secondary=other),
                tempfile.TemporaryDirectory() as directory,
                patch.dict(os.environ, RUNNER_TEMP=directory, PRIMARY=self.primary, SECONDARY=self.secondary, SECOND_WIDTH="true"),
                patch("generator_widths.prepare_secondary") as prepare,
                patch("subprocess.run") as build,
                patch("subprocess.check_output") as collect,
                patch("generator_widths.test_activities") as activities,
                patch("sys.stdout", new_callable=io.StringIO) as log,
            ):
                primary = apple.primary_result()
                results = []

                def execute(command, **options):
                    result = command[command.index("-resultBundlePath") + 1]
                    results.append(result)
                    if result == primary:
                        self.assertEqual(options["env"]["TEST_RUNNER_RC_GENERATOR_REVIEW"], capture.binding())
                        collect.return_value = self.make_result(command, self.tests)
                        return subprocess.CompletedProcess([], first, b"private")
                    self.assertNotIn("TEST_RUNNER_RC_GENERATOR_REVIEW", options.get("env", os.environ))
                    collect.return_value = self.make_result(command, [secondary], phone=self.secondary, model="iPhone 17 Pro Max")
                    return subprocess.CompletedProcess([], other, b"private")

                build.side_effect = execute
                activities.side_effect = [b"[]"] + [b"Generator width 402 pt"] * 3 + [b"Generator width 440 pt"] * 3
                self.assertEqual(widths.dispatch(["--hosted"]), first or other)
                prepare.assert_called_once()
                self.assertEqual(len(results), 2)
                self.assertEqual(results[0], primary)
                self.assertTrue(primary.is_dir())
                self.assertFalse(results[1].exists())
                self.assertEqual([call.args[0][-1] for call in collect.call_args_list], results)
                self.assertEqual(activities.call_args_list[0], call(primary, widths.FILTER_EDGE_CASE))
                self.assertEqual([call.args[0] for call in activities.call_args_list[1:]], [primary] * 3 + [results[1]] * 3)
                self.assertEqual(self.outputs.read_text().splitlines(), ["review=true", "width=402"])
                self.assertIn(f"xcodebuild exit {first}", log.getvalue())
                self.assertIn(f"xcodebuild exit {other}", log.getvalue())
                self.assertNotIn("private", log.getvalue() + self.output.getvalue())

    def test_wrong_primary_destination_cannot_supply_width_or_review(self):
        for code in (0, 65):
            self.outputs.write_text("")
            with (
                self.subTest(code=code),
                tempfile.TemporaryDirectory() as directory,
                patch.dict(os.environ, RUNNER_TEMP=directory, PRIMARY=self.primary, SECOND_WIDTH="false"),
                patch("generator_widths.report") as report,
                patch("subprocess.run") as build,
                patch("subprocess.check_output") as collect,
            ):
                def execute(command, **options):
                    collect.return_value = self.make_result(command, self.tests, phone=self.secondary)
                    return subprocess.CompletedProcess([], code, b"private")

                build.side_effect = execute
                self.assertEqual(widths.dispatch(["--hosted"]), code or 1)
                build.assert_called_once()
                collect.assert_called_once()
                report.assert_not_called()
                self.assertEqual(self.outputs.read_text(), "")

    def test_hosted_primary_rejects_a_reused_result_directory_before_testing(self):
        self.outputs.write_text("")
        with (
            patch.dict(os.environ, RUNNER_TEMP=str(self.outputs.parent), PRIMARY=self.primary, SECOND_WIDTH="false"),
            patch("subprocess.run") as build,
        ):
            apple.primary_result().mkdir(parents=True)
            self.assertEqual(widths.dispatch(["--hosted"]), 1)
            build.assert_not_called()
            self.assertEqual(self.outputs.read_text(), "")

    def test_secondary_checks_width_and_exit_without_changing_review(self):
        self.outputs.write_text("review=true\nwidth=402\n")
        for code, valid, first, second, expected in (
            (0, True, 402, 440, 0), (65, False, 402, 440, 65), (124, False, 402, None, 124),
            (0, True, 402, 402, 1), (0, True, None, 440, 1), (0, True, "", 440, 1), (0, False, 402, 440, 1),
        ):
            with (
                self.subTest(code=code, valid=valid, first=first, second=second),
                patch.dict(os.environ, SECONDARY=self.secondary, RUNNER_TEMP=str(self.outputs.parent)),
                patch("generator_widths.prepare_secondary") as prepare,
                patch("generator_widths.verified_tests", return_value=self.tests) as verified,
                patch("generator_widths.report", return_value=(valid, second)) as report,
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], code, b"private")) as build,
            ):
                self.assertEqual(widths.run_secondary(self.primary, first), expected)
                build.assert_called_once()
                command = build.call_args.args[0]
                self.assertEqual(command[:2], ["xcodebuild", "test-without-building"])
                self.assertIn(f"id={self.secondary}", command)
                self.assertIn("-only-testing:RealCoffeeiOSUITests/iOSGeneratorStableLayoutTests", command)
                derived = command[command.index("-derivedDataPath") + 1]
                prepare.assert_called_once_with(self.primary, self.secondary, derived)
                result = command[command.index("-resultBundlePath") + 1]
                self.assertFalse(result.exists())
                self.assertFalse(derived.exists())
                verified.assert_called_once_with(result, self.secondary, "iPhone 17 Pro Max")
                report.assert_called_once_with(result, self.tests, widths.REQUIRED, False, b"private")
                self.assertEqual(self.outputs.read_text(), "review=true\nwidth=402\n")

    def test_contradictory_secondary_pass_stays_red_without_changing_primary_review(self):
        self.outputs.write_text("review=true\nwidth=402\n")
        secondary = bundle(widths.UI, *sorted(widths.REQUIRED))
        secondary["nodeType"] = "UI test bundle"
        secondary["children"][0]["children"] = [{"nodeType": "Failure Message", "name": "private"}]
        with (
            patch.dict(os.environ, SECONDARY=self.secondary, RUNNER_TEMP=str(self.outputs.parent)),
            patch("generator_widths.prepare_secondary"),
            patch("generator_widths.verified_tests", return_value=[secondary]),
            patch("generator_widths.test_activities", return_value=b"Generator width 440 pt"),
            patch("subprocess.run", return_value=subprocess.CompletedProcess([], 0, b"private")),
        ):
            self.assertEqual(widths.run_secondary(self.primary, 402), 1)
            self.assertEqual(self.outputs.read_text(), "review=true\nwidth=402\n")

    def test_ui_result_requires_a_ui_test_bundle(self):
        with patch.dict(self.tests[-1], nodeType="Unit test bundle"):
            self.check_ios_rejection()

    def test_contradictory_passes_outside_filter_cases_block_review(self):
        cases = self.tests[-1]["children"]
        other = next(case for case in cases if case["nodeIdentifier"].startswith("iOSItemDetailTapTests/"))
        failure = {"nodeType": "Failure Message", "name": "private"}
        for evidence in (
            failure,
            {"nodeType": "Activity", "children": [failure]},
            {"nodeType": "Activity", "result": "Failed"},
        ):
            with self.subTest(evidence=evidence), patch.dict(other, children=[evidence]):
                self.check_ios_rejection()
        self.assertNotIn("private", self.output.getvalue())

    def check_ios_rejection(self):
        self.check_review(0, False)
        cases = self.tests[-1]["children"]
        generator = next(case for case in cases if case["nodeIdentifier"].startswith("iOSGeneratorStableLayoutTests/"))
        with patch.dict(generator, result="Failed"):
            self.check_review(65, False)

    def check_mac_unit_rejection(self):
        with patch("hosted_apple.subprocess.run") as run:
            run.return_value.stdout = json.dumps({"testNodes": self.mac})
            for status in (0, 65, 124):
                with self.subTest(status=status):
                    self.assertEqual(apple.finish("RealCoffee", Path("synthetic"), status), status or 1)
        self.assertFalse(self.outputs.exists())

    def test_each_ios_unit_bundle_requires_nonempty_all_passing_cases(self):
        self.check_required_unit_cases(self.tests[:2], self.check_ios_rejection)

    def test_each_mac_unit_bundle_requires_nonempty_all_passing_cases(self):
        self.check_required_unit_cases(self.mac, self.check_mac_unit_rejection)

    def check_required_unit_cases(self, units, check_rejection):
        for unit in units:
            with self.subTest(target=unit["name"]), patch.dict(unit, children=[]):
                check_rejection()
            with self.subTest(target=unit["name"]), patch.dict(unit, nodeType="UI test bundle"):
                check_rejection()
            extra = {"nodeType": "Test Case", "nodeIdentifier": "Other/testTwo()"}
            with patch.dict(unit, children=[*unit["children"], extra]):
                for result in ("Skipped", "Failed", "unknown", None):
                    with self.subTest(target=unit["name"], result=result):
                        extra["result"] = result
                        check_rejection()

    def test_contradictory_ios_unit_failures_block_review(self):
        self.check_contradictory_unit_failures(self.tests[:2], self.check_ios_rejection)

    def test_contradictory_mac_unit_failures_reject_results(self):
        self.check_contradictory_unit_failures(self.mac, self.check_mac_unit_rejection)

    def check_contradictory_unit_failures(self, units, check_rejection):
        failure = {"nodeType": "Failure Message", "name": "private"}
        with patch("sys.stdout", new_callable=io.StringIO) as log:
            for unit in units:
                case = unit["children"][0]
                with self.subTest(target=unit["name"], level="bundle"), patch.dict(unit, result="Failed"):
                    check_rejection()
                with self.subTest(target=unit["name"], level="suite"):
                    suite = {"nodeType": "Test Suite", "result": "Failed", "children": [case]}
                    with patch.dict(unit, children=[suite]):
                        check_rejection()
                with self.subTest(target=unit["name"], level="case"), patch.dict(case, children=[failure]):
                    check_rejection()
        self.assertNotIn("private", self.output.getvalue() + log.getvalue())

    def kit_bundle(self, live=LIVE_CASES):
        kit = bundle("RealCoffeeKitTests", "Kit/testOne()", *live)
        for case in kit["children"][1:]:
            case["result"] = "Skipped"
        return kit

    def test_kit_collector_rejection_does_not_hide_the_command_exit(self):
        kit = self.kit_bundle()
        kit["children"][1]["children"] = [{"nodeType": "Failure Message", "name": "private"}]
        for code in (0, 65, 124):
            self.outputs.write_text("")
            with (
                self.subTest(code=code),
                patch.dict(os.environ, RUNNER_TEMP=str(self.outputs.parent), GITHUB_WORKSPACE="/work", PRIMARY=self.primary),
                patch("subprocess.run") as build,
                patch("subprocess.check_output") as collect,
            ):
                def execute(command, **options):
                    collect.return_value = self.make_result(command, [kit])
                    return subprocess.CompletedProcess([], code, b"private")

                build.side_effect = execute
                self.assertEqual(widths.dispatch(["kit", "--hosted"]), code or 1)
                build.assert_called_once()
                collect.assert_called_once()
                command = build.call_args.args[0]
                self.check_primary_command(command, default_allowance="60")
                self.assertIn(f"platform=iOS Simulator,id={self.primary}", command)
                self.assertFalse(command[command.index("-resultBundlePath") + 1].exists())
                self.assertEqual(self.outputs.read_text(), "kit_command_passed=true\n" if code == 0 else "")
        self.assertNotIn("private", self.output.getvalue())

    def test_kit_allows_the_five_live_skips(self):
        kit = self.kit_bundle()
        apple.check_results("RealCoffeeKit", [kit])
        self.assertIn("RealCoffeeKitTests passed 1, skipped 5, other 0", self.output.getvalue())
        cases = kit["children"]
        kit["children"] = [cases[0], {"nodeType": "Test Suite", "result": "Skipped", "children": cases[1:]}]
        apple.check_results("RealCoffeeKit", [kit])

    def prefixed_kit(self, live=LIVE_CASES):
        kit = self.kit_bundle(live)
        for case in kit["children"][1:]:
            read = case["nodeIdentifier"].startswith("VaultStoreLiveTests/")
            reason = READ_SKIP if read else WRITE_SKIP
            case["children"] = [{"nodeType": "Failure Message", "name": f"Test skipped: {reason}"}]
        return kit

    def check_prefixed_kit(self, kit, valid=False):
        with patch("sys.stdout", new_callable=io.StringIO) as log:
            for code in (0, 65, 124):
                with self.subTest(code=code):
                    status = apple.finish("RealCoffeeKit", Path("kit"), code, nodes=[kit])
                    self.assertEqual(status, code or int(not valid))
        output = log.getvalue() + self.output.getvalue()
        self.assertNotIn("private", output)
        self.assertNotIn("Test skipped:", output)
        self.assertFalse(self.outputs.exists())

    def test_kit_accepts_a_complete_set_of_suite_specific_prefixed_skips(self):
        kit = self.prefixed_kit(reversed(LIVE_CASES))
        cases = kit["children"]
        cases[1]["children"][0]["children"] = []
        kit["children"] = [cases[0], {"nodeType": "Test Suite", "result": "Skipped", "children": cases[1:]}]
        self.check_prefixed_kit(kit, valid=True)
        self.assertIn("RealCoffeeKitTests passed 1, skipped 5, other 0", self.output.getvalue())
        self.assertNotIn("Live skip diagnostic", self.output.getvalue())

    def test_prefixed_kit_requires_five_distinct_expected_skips(self):
        for live in (
            LIVE_CASES[:1], LIVE_CASES[:-1], LIVE_CASES + LIVE_CASES[:1],
            LIVE_CASES[:-1] + LIVE_CASES[2:3], LIVE_CASES[:-1] + ("Other/testOther()",),
        ):
            with self.subTest(live=live):
                self.check_prefixed_kit(self.prefixed_kit(live))
        kit = self.prefixed_kit()
        for status in ("Passed", "Failed", "Expected Failure", "private", None):
            with self.subTest(status=status), patch.dict(kit["children"][-1], result=status):
                self.check_prefixed_kit(kit)
        with patch.dict(kit, result="Failed"):
            self.check_prefixed_kit(kit)
        with patch.dict(kit["children"][0], children=kit["children"][1]["children"]):
            self.check_prefixed_kit(kit)

    def test_prefixed_kit_rejects_missing_mixed_and_wrong_reasons_in_either_suite(self):
        kit = self.prefixed_kit()
        for index, expected, wrong in ((1, READ_SKIP, WRITE_SKIP), (-1, WRITE_SKIP, READ_SKIP)):
            case = kit["children"][index]
            original = case.pop("children")
            self.check_prefixed_kit(kit)
            case["children"] = original
            for name in (
                expected, f"Test skipped: {wrong}", f'Test skipped: "{expected}"',
                f"Test skipped: {expected} private", f"private Test skipped: {expected}", "",
            ):
                with self.subTest(index=index, name=name), patch.dict(original[0], name=name):
                    self.check_prefixed_kit(kit)

    def test_prefixed_kit_requires_one_direct_leaf_without_extra_fields(self):
        kit = self.prefixed_kit()
        case = kit["children"][-1]
        message, = case["children"]
        activity = {"nodeType": "Activity", "name": "private"}
        for children in (
            [], [message, message], [message, activity], [{**activity, "children": [message]}],
            [{**message, "children": [activity]}], [{**message, "children": {}}],
            [{**message, "details": "private"}], [{**message, "nodeType": "Skip Message"}],
            [{"nodeType": "Failure Message"}],
        ):
            with self.subTest(children=children), patch.dict(case, children=children):
                self.check_prefixed_kit(kit)
        for status in ("Skipped", "Passed", "Failed", "private", None):
            with self.subTest(status=status), patch.dict(message, result=status):
                self.check_prefixed_kit(kit)

    def test_prefixed_kit_rejects_relabelled_or_misplaced_messages(self):
        for kind in ("Skip Message", "Activity", "private"):
            with self.subTest(kind=kind):
                kit = self.prefixed_kit()
                for case in kit["children"][1:]:
                    case["children"][0]["nodeType"] = kind
                self.check_prefixed_kit(kit)
        kit = self.prefixed_kit()
        kit["children"].append({"nodeType": "Activity", "name": f"Test skipped: {READ_SKIP}"})
        self.check_prefixed_kit(kit)

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_kit_accepts_only_the_exact_direct_reason_for_each_skipped_suite(self, log):
        kit = self.kit_bundle()
        for case in kit["children"][1:]:
            read = case["nodeIdentifier"].startswith("VaultStoreLiveTests/")
            case["children"] = [{"nodeType": "Failure Message", "name": READ_SKIP if read else WRITE_SKIP}]
        apple.check_results("RealCoffeeKit", [kit])
        message = {"nodeType": "Failure Message", "name": READ_SKIP}
        for children in (
            [message, message], [message, {"nodeType": "Activity", "result": "Failed"}],
            [{"nodeType": "Activity", "children": [message]}],
            [{**message, "name": WRITE_SKIP}], [{**message, "result": "Failed"}],
            [{**message, "children": [{"nodeType": "Failure Message", "name": "private"}]}],
        ):
            with self.subTest(children=children), patch.dict(kit["children"][1], children=children):
                with self.assertRaises(apple.EvidenceError):
                    apple.check_results("RealCoffeeKit", [kit])
        with patch.dict(kit["children"][0], children=[message]), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        self.assertNotIn("private", log.getvalue() + self.output.getvalue())

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_unverified_live_diagnostics_remain_blocking_and_private(self, log):
        kit = self.kit_bundle()
        for name, category in (
            ("", "empty"), ("private", "other"), ("private " + READ_SKIP, "embedded"),
            (WRITE_SKIP, "wrong-suite"), ("private: " + READ_SKIP + " private", "embedded"),
            (f'Test skipped: "{READ_SKIP}"', "quoted-test-skip"),
            (f"Test skipped: {READ_SKIP}", "test-skip"), (f"Skipped: {READ_SKIP}", "skip"),
        ):
            kit["children"][1]["children"] = [{"nodeType": "Failure Message", "name": name}]
            with self.subTest(category=category):
                for code in (0, 65, 124):
                    self.assertEqual(apple.finish("RealCoffeeKit", Path("kit"), code, nodes=[kit]), code or 1)
                self.assertIn(f"Live skip diagnostic reason={category}", self.output.getvalue())
        self.assertNotIn("private", self.output.getvalue() + log.getvalue())
        self.assertFalse(self.outputs.exists())

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_ios_kit_requires_each_qualified_live_skip_exactly_once(self, log):
        other_suite = "Other/signOutClearsTheStoreAndTheKeychain()"
        for live in (
            (), LIVE_CASES[:-1], LIVE_CASES + LIVE_CASES[:1],
            LIVE_CASES[:-1] + LIVE_CASES[:1], LIVE_CASES[:-1] + (other_suite,),
            LIVE_CASES + ("Other/testExtra()",), tuple(f"Live/testCase{number}()" for number in range(5)),
        ):
            with self.subTest(live=live), self.assertRaises(apple.EvidenceError):
                apple.check_results("RealCoffeeKit", [self.kit_bundle(live)])

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_ios_kit_rejects_invalid_bundle_and_contradictory_results(self, log):
        kit = self.kit_bundle()
        cases = kit["children"]
        with self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit, cases[1]])
        with patch.dict(kit, children=cases[1:]), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        with patch.dict(cases[0], result="Failed"), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        with patch.dict(kit, nodeType="UI test bundle"), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        with patch.dict(kit, result="Failed"), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        with patch.dict(cases[0], nodeIdentifier=LIVE_CASES[0]), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        suite = {"nodeType": "Test Suite", "result": "Failed", "children": cases}
        with patch.dict(kit, children=[suite]), self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeKit", [kit])
        for case in cases[:2]:
            for evidence in (
                {"nodeType": "Failure Message", "name": "private"},
                {"nodeType": "Activity", "result": "Failed"},
            ):
                with self.subTest(case=case, evidence=evidence), patch.dict(case, children=[evidence]):
                    with self.assertRaises(apple.EvidenceError):
                        apple.check_results("RealCoffeeKit", [kit])
        self.assertNotIn("private", self.output.getvalue() + log.getvalue())

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_ios_kit_reports_only_fixed_categories_for_the_first_rejection(self, log):
        kit = self.kit_bundle()
        rejected = {
            "nodeType": "Activity\nprivate",
            "result": "Skipped\nprivate",
            "name": "/Users/private",
            "nodeIdentifier": "private",
        }
        failure = {"nodeType": "Failure Message", "name": "private"}
        kit["children"][1]["children"] = [
            {"nodeType": "Activity", "children": [rejected, failure]},
        ]
        with patch("hosted_apple.report") as report:
            for status in (0, 65, 124):
                with self.subTest(status=status):
                    report.reset_mock()
                    self.assertEqual(apple.finish("RealCoffeeKit", Path("synthetic"), status, nodes=[kit]), status or 1)
                    report.assert_called_with(
                        "Contradictory RealCoffeeKit results (node=other status=other context=under-live-skip)"
                    )
                    self.assertNotIn("private", str(report.call_args_list))
                    self.assertNotIn("node=failure-message", str(report.call_args_list))
        self.assertNotIn("private", log.getvalue())
        self.assertFalse(self.outputs.exists())

    @patch("sys.stdout", new_callable=io.StringIO)
    def test_ios_kit_rejection_distinguishes_live_skips_from_other_cases(self, log):
        kit = self.kit_bundle()
        cases = kit["children"]
        for members, context in (
            (cases, "mixed-cases"), (cases[1:], "live-skips-only"),
            (cases[:1], "no-live-skips"), ([], "no-cases"),
        ):
            suite = {"nodeType": "Test Suite", "result": "Failed", "children": members}
            with self.subTest(context=context), patch.dict(kit, children=[suite]):
                with self.assertRaises(apple.EvidenceError) as error:
                    apple.check_results("RealCoffeeKit", [kit])
                self.assertEqual(
                    str(error.exception),
                    f"Contradictory RealCoffeeKit results (node=suite status=failed context={context})",
                )
        with patch.dict(cases[1], result="Passed"), self.assertRaises(apple.EvidenceError) as error:
            apple.check_results("RealCoffeeKit", [kit])
        self.assertEqual(
            str(error.exception),
            "Expected offline RealCoffeeKit live skip (node=case status=passed context=live-case)",
        )
        for case, context in ((cases[1], "under-live-skip"), (cases[0], "under-other-case")):
            for node, category in (
                ({"nodeType": "Failure Message"}, "node=failure-message status=missing"),
                ({"nodeType": "Activity", "result": "Skipped"}, "node=activity status=skipped"),
                ({"nodeType": ["private"], "result": {"private": 1}}, "node=other status=other"),
            ):
                with self.subTest(context=context, category=category), patch.dict(case, children=[node]):
                    with self.assertRaises(apple.EvidenceError) as error:
                        apple.check_results("RealCoffeeKit", [kit])
                    self.assertEqual(
                        str(error.exception),
                        f"Contradictory RealCoffeeKit results ({category} context={context})",
                    )

    def test_failed_skipped_or_contradictory_filter_blocks_review(self):
        cases = self.tests[-1]["children"]
        other = next(case for case in cases if case["nodeIdentifier"].startswith("iOSItemDetailTapTests/"))
        other["result"] = "Failed"
        required = set(apple.capture_cases(self.ui).values())
        filters = [case for case in cases if case["nodeIdentifier"] in required]
        self.assertEqual(len(filters), 2)
        for case in filters:
            for status in ("Failed", "Skipped", "unknown", None):
                with self.subTest(name=case["nodeIdentifier"], status=status):
                    case["result"] = status
                    self.check_review(65, False)
            case.update(result="Passed", children=[{"nodeType": "Failure Message", "name": "private"}])
            self.check_review(65, False)
            case.pop("children")

    def test_unrelated_failure_requires_an_exact_inventory(self):
        cases = self.tests[-1]["children"]
        cases[-1]["result"] = "Failed"
        cases.append(cases[0])
        self.check_review(65, False)
        cases.pop()
        first = cases.pop(0)
        self.check_review(65, False)
        cases.insert(0, first)
        cases[-2]["result"] = "Skipped"
        self.check_review(65, False)
        cases[-2]["result"] = "Passed"
        self.tests[0]["children"][0]["result"] = "Failed"
        self.check_review(65, False)
        self.tests.pop(0)
        self.check_review(65, False)

    def test_ambiguous_filter_case_blocks_review_even_when_both_variants_pass(self):
        extra, = apple.CAPTURES["filter-bar-scrolled"].difference(self.ui)
        cases = self.tests[-1]["children"]
        cases.append({"nodeType": "Test Case", "nodeIdentifier": extra, "result": "Passed"})
        with patch("hosted_apple.ui_cases", return_value=self.ui | {extra}):
            self.check_review(0, False)
            cases[-2]["result"] = "Failed"
            self.check_review(65, False)

    def test_incomplete_capture_step_fails_separately_without_private_details(self):
        with patch("hosted_apple.captures", side_effect=FileNotFoundError("private")):
            self.assertNotEqual(apple.review(Path("synthetic")), 0)
        self.assertIn("Incomplete filter bar evidence", self.output.getvalue())
        self.assertNotIn("private", self.output.getvalue())

    def test_current_cases_including_new_methods_must_all_run(self):
        apple.check_results("RealCoffeeiOS", self.tests)
        with self.assertRaises(ValueError):
            apple.check_results("RealCoffeeiOS", self.tests[1:])
        with patch("hosted_apple.ui_cases", return_value=self.ui | {"Added/testNew()"}):
            with self.assertRaises(ValueError):
                apple.check_results("RealCoffeeiOS", self.tests)
        case = self.tests[-1]["children"][0]
        for result in ("Skipped", "Failed", "unknown"):
            case.update(result=result, details="private value")
            with self.subTest(result=result), self.assertRaises(ValueError):
                apple.check_results("RealCoffeeiOS", self.tests)
        self.assertNotIn("private value", self.output.getvalue())

    def test_failure_reports_only_bounded_case_information(self):
        first, second, third, fourth = self.tests[-1]["children"][:4]
        first.update(result="Failed", durationInSeconds=60.017, children=[
            {"nodeType": "Failure Message", "name": "Exceeded execution time allowance (private)"},
        ])
        second.update(result="Failed", duration="2.5s", children=[
            {"nodeType": "Failure Message", "name": "/Users/private/private.swift:4: XCTAssertEqual failed: private"},
        ])
        third.update(result="Failed", duration="private", children=[
            {"nodeType": "Failure Message", "name": "iOSItemDetailTapTests.swift:999999: private"},
        ])
        fourth.update(durationInSeconds=1.25)
        with patch("sys.stdout", new_callable=io.StringIO) as log, self.assertRaises(apple.EvidenceError):
            apple.check_results("RealCoffeeiOS", self.tests)
        output = self.output.getvalue() + log.getvalue()
        self.assertIn(f"{first['nodeIdentifier']} Failed duration=60.017s failure=timeout", output)
        self.assertIn(f"{second['nodeIdentifier']} Failed duration=2.500s failure=assertion", output)
        self.assertIn(f"{third['nodeIdentifier']} Failed duration=unknown failure=unknown", output)
        self.assertIn(f"{fourth['nodeIdentifier']} Passed duration=1.250s", output)
        self.assertNotIn("private", output)
        self.assertNotIn("999999", output)

    def test_xctest_output_supplements_only_the_matching_case_and_preserves_exit(self):
        name = "iOSItemDetailTapTests/testCardScreenshot()"
        cases = self.tests[-1]["children"]
        case = next(item for item in cases if item["nodeIdentifier"] == name)
        case.update(result="Failed", durationInSeconds=-1)
        identifier = "-[RealCoffeeiOSUITests.iOSItemDetailTapTests testCardScreenshot]"
        console = (
            "/Users/private/Other.swift:2: error: -[private testOther] : Timed out\n"
            f"/Users/private/iOSItemDetailTapTests.swift:17: error: {identifier} : XCTAssertTrue failed - private\n"
            f"Test Case '{identifier}' failed (12.456 seconds).\n"
        )
        with patch("hosted_apple.captures") as captures:
            with patch("sys.stdout", new_callable=io.StringIO) as log:
                self.assertEqual(apple.finish("RealCoffeeiOS", Path("failed"), 65, console, nodes=self.tests), 65)
            captures.assert_not_called()
        output = self.output.getvalue() + log.getvalue()
        self.assertIn(f"{name} Failed duration=12.456s failure=assertion at iOSItemDetailTapTests.swift:17", output)
        self.assertNotIn("private", output)
        self.assertNotIn("XCTAssertTrue", output)
        self.assertNotIn("Other.swift", output)

    def test_focus_tests_are_required_even_when_other_tests_pass(self):
        apple.check_results("RealCoffee", self.mac)
        app = self.mac[0]
        for missing in app["children"]:
            remaining = [case for case in app["children"] if case != missing]
            with self.subTest(missing=missing["nodeIdentifier"]), patch.dict(app, children=remaining):
                with self.assertRaisesRegex(apple.EvidenceError, "Missing "):
                    apple.check_results("RealCoffee", self.mac)

    def test_failed_command_with_complete_results_never_publishes_captures(self):
        with patch("hosted_apple.captures") as captures:
            self.assertEqual(apple.finish("RealCoffeeiOS", Path("failed"), 65, nodes=self.tests), 65)
            captures.assert_not_called()

    def test_collection_preserves_failed_command_even_when_results_are_missing(self):
        with patch("hosted_apple.collect", side_effect=FileNotFoundError("private value")):
            self.assertEqual(apple.finish("RealCoffeeiOS", Path("missing"), 65), 65)
            self.assertNotEqual(apple.finish("RealCoffeeiOS", Path("missing"), 0), 0)
        self.assertNotIn("private value", self.output.getvalue())


class GeneratorCaptureTests(unittest.TestCase):
    primary = "11111111-1111-1111-1111-111111111111"
    suffix = "_0_BCF7BE1B-06FD-4D53-B1AE-0227DBB4B0E6.json"

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.review = self.root / "review"
        self.review.mkdir()
        env = patch.dict(
            os.environ, PRIMARY=self.primary, PRIMARY_WIDTH="402", GITHUB_RUN_ID="1234",
            GITHUB_RUN_ATTEMPT="2", GITHUB_SHA="a" * 40, RUNNER_TEMP=str(self.root), REVIEW_DIR=str(self.review),
        )
        env.start()
        self.addCleanup(env.stop)
        self.result = apple.primary_result()
        self.result.mkdir(parents=True)
        self.log = io.StringIO()
        for name in ("sys.stdout", "sys.stderr"):
            output = patch(name, self.log)
            output.start()
            self.addCleanup(output.stop)
        reporter = patch("hosted_apple.report", self.log.write)
        reporter.start()
        self.addCleanup(reporter.stop)
        self.bundle = bundle(apple.UI, widths.LENGTH_CASE)
        self.bundle["nodeType"] = "UI test bundle"
        self.device = {
            "deviceId": self.primary, "deviceName": "private", "modelName": "iPhone 17",
            "osVersion": "26.5", "platform": "iOS Simulator",
        }
        self.pair = [self.endpoint(8, 0), self.endpoint(128, 12)]
        self.case = widths.LENGTH_CASE
        self.payload = None
        self.transform = lambda items: items
        self.error = None
        self.missing = False

    def tearDown(self):
        log = self.log.getvalue()
        for text in ("private", self.primary, self.suffix, capture.binding()):
            self.assertNotIn(text, log)
        for endpoint in self.pair:
            for key in ("slider", "stepper"):
                for field in ("proof", "axProof", "raster"):
                    self.assertNotIn(endpoint[key][field], log)

    def raster_record(self, key, geometry, length, compressed):
        host = ":".join(map(str, geometry[f"{key}-host"]))
        control = ":".join(map(str, geometry[key]))
        prefix = f"isolated-v2:{capture.binding()}:{length}:{key}:{host}:"
        proof = prefix + hashlib.sha256(prefix.encode() + compressed).hexdigest()
        return {
            "raster": base64.b64encode(compressed).decode(),
            "proof": proof,
            "axProof": hashlib.sha256(f"ui-ax-v1:{control}:{host}:{proof}:".encode() + compressed).hexdigest(),
        }

    def control(self, key, geometry, length):
        x, y, right, bottom = geometry[f"{key}-host"]
        ax_left, ax_top, ax_right, _ = geometry[key]
        width = right - x
        height = bottom - y
        rows = [b"\xff" * (4 * width) for _ in range(height)]
        mark = (ax_left + 16 if length == 8 else ax_right - 17) - x
        line = ax_top - y + 10
        rows[line] = rows[line][:4 * mark] + b"\0\0\0\xff" + rows[line][4 * (mark + 1):]
        outside_ax = 5
        rows[0] = rows[0][:4 * outside_ax] + b"\x33\x33\x33\xff" + rows[0][4 * (outside_ax + 1):]
        return self.raster_record(key, geometry, length, zlib.compress(b"".join(rows), wbits=-15))

    def endpoint(self, length, shift):
        geometry = {
            "screen": [0, 0, 1206, 2622], "output": [108, 610, 910, 1160],
            "regenerate": [940, 830, 1050, 940], "stepper": [810, 1530 + shift, 1086, 1632 + shift],
            "slider": [120, 1680 + shift, 1086, 1782 + shift],
            "stepper-host": [108, 1524 + shift, 1098, 1638 + shift],
            "slider-host": [108, 1674 + shift, 1098, 1788 + shift],
        }
        return {
            "binding": capture.binding(), "length": length, "before": geometry, "after": deepcopy(geometry),
            "stepper": self.control("stepper", geometry, length),
            "slider": self.control("slider", geometry, length),
        }

    def export(self, command, *, check, capture_output):
        self.assertTrue(check and capture_output)
        self.assertEqual(command[:-1], [
            "xcrun", "xcresulttool", "export", "attachments", "--path", self.result,
            "--test-id", widths.LENGTH_CASE, "--output-path",
        ])
        directory = command[-1]
        directory.mkdir()
        data = json.dumps(self.pair).encode()
        digest = hashlib.sha256(data).hexdigest()
        label = "review-generator-" + digest + self.suffix
        raw = {"suggestedHumanReadableName": "generator-length-8.png", "exportedFileName": "full.png"}
        item = {"suggestedHumanReadableName": label, "exportedFileName": "pair.json", "isAssociatedWithFailure": False}
        manifest = [{"testIdentifier": self.case, "attachments": self.transform([raw, item])}]
        (directory / "manifest.json").write_text(json.dumps(manifest))
        (directory / "full.png").write_bytes(b"private")
        if not self.missing:
            (directory / "pair.json").write_bytes(self.payload or data)
        if self.error:
            raise self.error

    def run_review(self):
        device = json.dumps({"devices": [self.device], "testNodes": [self.bundle]}).encode()
        with patch("subprocess.check_output", return_value=device), patch("subprocess.run", side_effect=self.export):
            return widths.dispatch(["review-generator"])

    def rejected(self):
        self.assertNotEqual(self.run_review(), 0)
        self.assertEqual(list(self.review.iterdir()), [])

    def raster(self, length):
        png = (self.review / f"generator-length-{length}.png").read_bytes()
        self.assertEqual(png[:8], b"\x89PNG\r\n\x1a\n")
        chunks = []
        remaining = png[8:]
        while remaining:
            size, kind = struct.unpack(">I4s", remaining[:8])
            body = remaining[8:8 + size]
            self.assertEqual(remaining[8 + size:12 + size], struct.pack(">I", zlib.crc32(kind + body)))
            chunks.append((kind, body))
            remaining = remaining[12 + size:]
        self.assertEqual([kind for kind, _ in chunks], [b"IHDR", b"IDAT", b"IEND"])
        w, h, depth, color, compression, filtering, interlace = struct.unpack(">IIBBBBB", chunks[0][1])
        self.assertEqual((w, depth, color, compression, filtering, interlace), (1206, 8, 6, 0, 0, 0))
        data = zlib.decompress(chunks[1][1])
        stride = 4 * w + 1
        self.assertEqual(len(data), stride * h)
        self.assertEqual(data[::stride], b"\0" * h)
        return [data[index + 1:index + stride] for index in range(0, len(data), stride)]

    def test_pair_keeps_native_scale_and_known_displacement_on_a_shared_blank_canvas(self):
        self.assertEqual(self.run_review(), 0)
        self.assertEqual(sorted(path.name for path in self.review.iterdir()), [
            "generator-length-128.png", "generator-length-8.png",
        ])
        low, high = self.raster(8), self.raster(128)
        self.assertEqual(len(low), len(high))
        for rows, endpoint in zip((low, high), self.pair):
            expected = [bytearray(b"\xee\xee\xee\xff" * 1206) for _ in rows]
            for control in ("slider", "stepper"):
                host_x, host_y, host_right, _ = endpoint["before"][f"{control}-host"]
                x, y, right, bottom = endpoint["before"][control]
                pixels = zlib.decompress(base64.b64decode(endpoint[control]["raster"]), wbits=-15)
                self.assertEqual(pixels[20:24], b"\x33\x33\x33\xff")
                stride = 4 * (host_right - host_x)
                for line in range(y, bottom):
                    offset = (line - host_y) * stride + 4 * (x - host_x)
                    source = pixels[offset:offset + 4 * (right - x)]
                    expected[line - 1524 + 24][4 * x:4 * right] = source
            self.assertTrue(rows == expected)

    def test_aligned_endpoints_with_distinct_slider_pixels_are_accepted(self):
        self.pair[1] = self.endpoint(128, 0)
        self.assertEqual(self.run_review(), 0)
        x, y, right, bottom = self.pair[0]["before"]["slider-host"]
        row = y - self.pair[0]["before"]["stepper-host"][1] + 24
        low = self.raster(8)[row:row + bottom - y]
        high = self.raster(128)[row:row + bottom - y]
        self.assertNotEqual([line[4 * x:4 * right] for line in low], [line[4 * x:4 * right] for line in high])

    def test_identical_slider_pixels_at_different_heights_are_rejected(self):
        low, high = self.pair
        raster = base64.b64decode(low["slider"]["raster"])
        with patch.dict(high, slider=self.raster_record("slider", high["before"], 128, raster)):
            self.rejected()
        padding_changed = b"\xaa\xaa\xaa\xff" + zlib.decompress(raster, wbits=-15)[4:]
        compressed = zlib.compress(padding_changed, wbits=-15)
        with patch.dict(high, slider=self.raster_record("slider", high["before"], 128, compressed)):
            self.rejected()

    def test_geometry_diagnostics_are_bounded_and_do_not_export(self):
        valid = "Generator capture 8 slider-hit-host-top-4to12px"
        stages = [valid, "Generator capture 128 stepper-ink-host-right-over12px"]
        invalid = [
            "Generator capture 8 slider-hit-host-top-402px",
            "Generator capture 8 slider-ink-host-center-1px",
            "Generator capture 8 slider-hit-host-top-4to12px private",
        ]
        widths.report_capture_stages(json.dumps({"activities": [{"title": title} for title in invalid + stages]}))
        self.assertEqual(self.log.getvalue().splitlines(), stages)
        self.assertEqual(list(self.review.iterdir()), [])

    def test_unstable_clipped_overlapping_and_non_control_regions_never_leave_the_runner(self):
        for key, rect in (
            ("stepper", [810, 1632, 1086, 1734]), ("slider", [-1, 1680, 965, 1782]),
            ("slider", [120, 1680, 1207, 1782]), ("slider", [120, 2490, 1086, 2592]),
            ("slider", [120, 1680, 1086, 1680]), ("slider", [120, 1680, 1086, 2140]),
            ("stepper", [0, 0, 276, 102]), ("stepper", [810, 1530, 1086, 1632.5]),
            ("output", [108, 610, 910, 1550]), ("regenerate", [940, 1510, 1050, 1620]),
            ("screen", [0, 0, 1320, 2868]),
            ("stepper-host", [811, 1524, 1098, 1638]), ("slider-host", [108, 1637, 1098, 1788]),
            ("slider-host", [108, 1674, 1098, 1781]), ("stepper-host", [29, 1524, 1098, 1638]),
        ):
            low = self.pair[0]
            with self.subTest(key=key, rect=rect), patch.dict(low["before"], {key: rect}), patch.dict(low["after"], {key: rect}):
                self.rejected()
        low = self.pair[0]
        shifted = [120, 1681, 1086, 1783]
        with patch.dict(low["after"], slider=shifted):
            self.rejected()
            with patch.dict(low["before"], slider=shifted):
                self.rejected()

    def test_isolated_payload_requires_an_exact_digest_and_current_schema(self):
        low, high = self.pair
        slider = high["slider"]
        for change in (
            {"raster": low["slider"]["raster"]}, {"raster": "private!"},
            {"proof": "0" * 64}, {"metadata": "private"},
            {"proof": slider["proof"].replace("isolated-v2:", "isolated-v1:")},
        ):
            with self.subTest(fields=list(change)), patch.dict(slider, change):
                self.rejected()
        for control in ("stepper", "slider"):
            with patch.dict(high, {control: low[control]}):
                self.rejected()

    def test_digest_of_composited_pixels_is_not_isolated_provenance(self):
        legacy = deepcopy(self.pair)
        for endpoint in legacy:
            for geometry in (endpoint["before"], endpoint["after"]):
                del geometry["slider-host"]
                del geometry["stepper-host"]
            for key in ("slider", "stepper"):
                rect = endpoint["before"][key]
                left, top, right, bottom = rect
                width = right - left
                height = bottom - top
                rows = [bytearray(b"\xff" * (4 * width)) for _ in range(height)]
                rows[10][40:44] = b"\x20\x40\x60\xff"
                interior = b"".join(row[12:-12] for row in rows[3:-3])
                coords = ":".join(map(str, rect))
                prefix = f"isolated-v1:{endpoint['binding']}:{endpoint['length']}:{key}:{coords}:"
                endpoint[key] = {
                    "width": width, "height": height, "pixels": base64.b64encode(b"".join(rows)).decode(),
                    "proof": prefix + hashlib.sha256(prefix.encode() + interior).hexdigest(),
                }
        with patch.object(self, "pair", legacy):
            self.rejected()

    def test_correct_digest_cannot_rescue_corrupt_oversized_or_invisible_rasters(self):
        endpoint = self.pair[0]
        compressed = base64.b64decode(endpoint["slider"]["raster"])
        pixels = zlib.decompress(compressed, wbits=-15)
        invalid_rasters = (
            pixels + b"\xff", pixels[4:], pixels[:3] + b"\0" + pixels[4:],
            b"\xff" * len(pixels), pixels[:40] + b"\xff" * (len(pixels) - 40),
        )
        invalid_streams = [b"not a deflate stream", compressed[:-1], compressed + compressed, b"\0" * 45001]
        invalid_streams.extend(zlib.compress(raster, wbits=-15) for raster in invalid_rasters)
        for invalid in invalid_streams:
            record = self.raster_record("slider", endpoint["before"], 8, invalid)
            with self.subTest(size=len(invalid)), patch.dict(endpoint, slider=record):
                self.rejected()

    def test_independent_ax_geometry_rejects_moved_or_clipped_hosts(self):
        endpoint = self.pair[0]
        with patch.dict(endpoint["after"], {"slider-host": [108, 1675, 1098, 1789]}):
            self.rejected()
        moved = {"slider-host": [108, 1675, 1098, 1789]}
        with patch.dict(endpoint["before"], moved), patch.dict(endpoint["after"], moved):
            self.rejected()
        clipped = [108, 1681, 1098, 1795]
        compressed = base64.b64decode(endpoint["slider"]["raster"])
        geometry = {**endpoint["before"], "slider-host": clipped}
        with (
            patch.dict(endpoint["before"], {"slider-host": clipped}),
            patch.dict(endpoint["after"], {"slider-host": clipped}),
            patch.dict(endpoint, slider=self.raster_record("slider", geometry, 8, compressed)),
        ):
            self.rejected()

    def test_isolated_proof_cannot_be_rebound_to_another_control_or_endpoint(self):
        low, high = self.pair
        slider = low["slider"]
        for proof in (low["stepper"]["proof"], high["slider"]["proof"], slider["proof"].replace(":1674:", ":1675:")):
            with patch.dict(slider, proof=proof):
                self.rejected()

    def test_ax_envelope_rejects_rebinding_either_control_on_either_axis(self):
        for endpoint in self.pair:
            for key in ("slider", "stepper"):
                for dx, dy in ((1, 0), (0, 1)):
                    for region in (key, f"{key}-host"):
                        left, top, right, bottom = endpoint["before"][region]
                        shift = {region: [left + dx, top + dy, right + dx, bottom + dy]}
                        with (
                            self.subTest(length=endpoint["length"], region=region, dx=dx, dy=dy),
                            patch.dict(endpoint["before"], shift),
                            patch.dict(endpoint["after"], shift),
                        ):
                            current = endpoint[key]
                            compressed = base64.b64decode(current["raster"])
                            record = self.raster_record(key, endpoint["before"], endpoint["length"], compressed)
                            with patch.dict(endpoint, {key: {**record, "axProof": current["axProof"]}}):
                                self.rejected()

    def test_ax_envelope_rejects_substitution_and_stale_pairs_with_current_app_proofs(self):
        with patch.dict(os.environ, GITHUB_RUN_ATTEMPT="1"):
            stale = [self.endpoint(8, 0), self.endpoint(128, 12)]
        low, high = self.pair
        for endpoint, other, expired in ((low, high, stale[0]), (high, low, stale[1])):
            for key, different in (("slider", "stepper"), ("stepper", "slider")):
                control = endpoint[key]
                app_only = {field: control[field] for field in ("raster", "proof")}
                with patch.dict(endpoint, {key: app_only}):
                    self.rejected()
                for invalid in (other[key]["axProof"], endpoint[different]["axProof"], expired[key]["axProof"], "private"):
                    with self.subTest(length=endpoint["length"], key=key), patch.dict(control, axProof=invalid):
                        self.rejected()
                compressed = base64.b64decode(other[key]["raster"])
                record = self.raster_record(key, endpoint["before"], endpoint["length"], compressed)
                with patch.dict(endpoint, {key: {**record, "axProof": control["axProof"]}}):
                    self.rejected()
        current_proofs_with_stale_ax = deepcopy(self.pair)
        for endpoint, expired in zip(current_proofs_with_stale_ax, stale):
            for key in ("slider", "stepper"):
                endpoint[key]["axProof"] = expired[key]["axProof"]
        with patch.object(self, "pair", current_proofs_with_stale_ax):
            self.rejected()

    def test_capture_diagnostics_only_report_exact_allowlisted_activity_titles(self):
        stages = (
            "inactive", "source", "app-visibility", "foreign-window", "surface-bounds",
            "capture-channel", "ax-snapshot", "ax-markers", "ax-marker-frame",
            "ax-bounds", "ax-obstruction", "proof-response", "proof-request", "proof-binding", "proof-bounds",
            "proof-payload", "unstable", "captured", "live-slider-identity", "live-slider-frame", "live-slider-hit",
            "live-stepper-identity", "live-stepper-frame", "live-stepper-label", "live-stepper-actions",
            "live-stepper-action-frame", "live-stepper-action-state", "live-stepper-action-hit",
            "live-stepper-action-unstable", "ax-output-identity", "ax-output-value", "ax-regenerate-identity",
            "ax-regenerate-frame", "ax-slider-identity", "ax-slider-frame", "ax-stepper-identity", "ax-stepper-frame",
            "ax-stepper-label", "ax-host-frame", "ax-control-containment", "ax-output-separation", "ax-host-overlap",
        )
        obstruction = (
            "surface-hit", "surface-layer-fixtures", "surface-list", "surface-list-bounds", "surface-layers",
            "surface-visibility", "surface-stepper-range", "surface-visual", "raster",
        )
        layer_reasons = (
            "branch-identity", "branch-placement", "branch-geometry", "branch-animation", "branch-visibility",
            "branch-mask", "branch-filter", "branch-rasterization", "branch-subclass", "branch-clip", "branch-border",
            "sibling-identity", "sibling-geometry", "sibling-animation", "sibling-filter", "sibling-rasterization",
            "sibling-shadow", "sibling-subclass", "sibling-unbounded-subclass", "sibling-contents",
            "sibling-unbounded-contents", "sibling-background", "sibling-border", "sibling-shape",
            "sibling-shape-geometry", "sibling-display",
        )
        layers = tuple(f"surface-{tree}-{reason}" for tree in ("model", "presentation") for reason in layer_reasons)
        scoped = tuple(f"{key}-{code}" for key in ("slider", "stepper") for code in obstruction + layers)
        titles = [f"Generator capture {length} {stage}" for length in (8, 128) for stage in stages + obstruction + scoped]
        rejected = [
            "Generator capture 8 geometry", "Generator capture 7 captured", "Generator capture 8 unknown",
            "prefix Generator capture 8 ax-bounds", "Generator capture 8 raster private",
            "Generator capture 128 ax-controls-extra", "Generator capture 128 ax-obstruction\n",
            "Generator capture 8 surface-obstruction", "Generator capture 8 surface-model-private",
            "Generator capture 128 private-surface-list", "Generator capture 128 stepper-surface-presentation-unknown extra",
            "Generator capture 8 slider-surface-model-branch-private", "Generator capture 8 slider-surface-model-branch-123",
            "Generator capture 8 slider-surface-model-sibling-clip", "Generator capture 8 surface-model-branch-clip",
            "Generator capture 128 stepper-surface-presentation-sibling-filter extra",
        ]
        activities = [{"title": title} for title in titles + rejected + titles[:1]]
        widths.report_capture_stages(json.dumps({
            "testIdentifier": widths.LENGTH_CASE,
            "activities": [{"title": "private", "childActivities": activities}],
        }).encode())
        self.assertCountEqual(self.log.getvalue().splitlines(), titles)

    def test_window_and_sibling_diagnostics_only_report_fixed_outcomes(self):
        prefix = "Generator capture 8 slider-surface-"
        stages = [f"{tree}-window-{outcome}" for tree in ("model", "presentation")
                  for outcome in ("equal", "different", "unavailable")]
        stages.extend(
            f"{tree}-sibling-site-{site}-bounds-{bounds}"
            for tree in ("model", "presentation")
            for site in ("same-cell", "other-cell", "reusable-view", "unidentified")
            for bounds in ("overlap", "disjoint", "unknown")
        )
        allowed = [prefix + stage for stage in stages]
        rejected = [prefix + stage for stage in (
            "window-equal", "model-window-private", "presentation-window-equal extra",
            "model-sibling-site-other-cell-bounds-123", "model-sibling-site-private-bounds-overlap",
            "presentation-sibling-site-same-cell-bounds-overlap\n",
        )]
        widths.report_capture_stages(json.dumps({"activities": [{"title": title} for title in allowed + rejected]}).encode())
        self.assertCountEqual(self.log.getvalue().splitlines(), allowed)

    def test_leaf_diagnostics_only_report_bounded_unambiguous_structural_codes(self):
        leaf = (
            "Generator capture 8 ax-leaf-before-1-stepper_ax-obstruction-leaf-frame"
            "_parent-other-equal_enclosing-inside_control-cell_marker-sibling_host-bottom_ink-below"
        )
        overflow = "Generator capture 8 ax-leaf-before-overflow"
        conflict = leaf.replace("before-1", "before-2")
        titles = [
            leaf, leaf, overflow, conflict, conflict.replace("ink-below", "ink-inside"),
            leaf.replace("before-1", "before-9"), leaf.replace("parent-other", "parent-private"),
            leaf.replace("ink-below", "ink-401"), leaf + "\n", leaf + " private",
        ]
        widths.report_capture_stages(json.dumps({"activities": [{"title": title} for title in titles]}).encode())
        self.assertCountEqual(self.log.getvalue().splitlines(), [leaf, overflow])

    def test_capture_diagnostics_read_root_arrays_and_wrapped_subactivities(self):
        low = {"title": "Generator capture 8 proof-response"}
        high = {"title": "Generator capture 128 ax-snapshot"}
        action = {"title": "Generator capture 8 live-stepper-action-hit"}
        ignored = {"title": "Generator capture 128 captured"}
        for data in (
            [{**low, "subactivities": [high, action], "attachments": [ignored]}],
            {"result": {"testIdentifier": widths.LENGTH_CASE, "activities": [
                {"activity": {**low, "subActivities": [high, action], "attachment": ignored}},
            ]}},
        ):
            with self.subTest(root=type(data).__name__):
                self.log.truncate(0)
                self.log.seek(0)
                widths.report_capture_stages(json.dumps(data).encode())
                self.assertEqual(self.log.getvalue().splitlines(), [action["title"], low["title"], high["title"]])

    def test_capture_diagnostics_ignore_malformed_or_unrelated_records_and_attachment_titles(self):
        marker = "Generator capture 128 captured"
        for record in (
            b"Generator capture 128 captured",
            b'{"activities":[{"title":"private","title":"Generator capture 128 captured"}]}',
            json.dumps({"testIdentifier": "Private/testOther()", "activities": [{"title": marker}]}).encode(),
            json.dumps({"activities": [
                {"title": "private", "label": marker, "attachments": [{"activities": [{"title": marker}]}]},
            ]}).encode(),
            json.dumps({"activities": [
                {"title": marker}, {"testIdentifier": "Private/testOther()", "subactivities": [{"title": marker}]},
            ]}).encode(),
        ):
            self.log.truncate(0)
            self.log.seek(0)
            widths.report_capture_stages(record)
            self.assertEqual(self.log.getvalue().splitlines(), ["Generator capture diagnostics unavailable"])

    def test_verified_capture_failure_codes_are_diagnostic_only(self):
        failures = {
            "8": ["live-stepper-action-hit", "proof-format", "proof-transport", "surface-layers"],
            "128": ["ax-marker-frame", "ax-obstruction-leaf-frame", "proof-bounds", "surface-list-bounds"],
        }
        failure = {"binding": capture.binding(), "failures": failures}
        with patch.object(self, "pair", failure):
            self.rejected()
        self.assertIn("Generator capture fallback 8 live-stepper-action-hit\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 8 proof-format\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 8 proof-transport\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 128 ax-marker-frame\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 128 ax-obstruction-leaf-frame\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 128 proof-bounds\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 8 surface-layers\n", self.log.getvalue())
        self.assertIn("Generator capture fallback 128 surface-list-bounds\n", self.log.getvalue())
        self.assertNotIn("Verified generator pair attachment", self.log.getvalue())

    def test_unverified_capture_failure_codes_are_not_reported(self):
        for change in (
            {"binding": "a" * 64}, {"failures": {"8": ["captured"]}}, {"failures": {"8": ["ax-markers\n"]}},
            {"failures": {"7": ["ax-markers"], "8": ["ax-snapshot"]}}, {"failures": {"128": ["private"]}},
            {"failures": {"8": ["ax-markers"], "128": []}},
            {"failures": {"8": ["ax-markers", "ax-markers"]}},
            {"failures": {"8": ["live-stepper-action-hit", "private"]}},
            {"failures": {"8": "ax-markers"}}, {"failures": {"8": [["ax-markers"]]}},
        ):
            failure = {"binding": capture.binding(), "failures": {"8": ["ax-markers"]}, **change}
            with self.subTest(fields=list(change)), patch.object(self, "pair", failure):
                self.rejected()
        self.assertNotIn("Generator capture fallback", self.log.getvalue())

    def test_export_failure_reports_only_the_fixed_exporter_checkpoint(self):
        self.error = subprocess.CalledProcessError(65, "private", output=b"private", stderr=b"private")
        self.rejected()
        self.assertIn("Generator exporter attachment-export failed\n", self.log.getvalue())
        self.assertNotIn("Verified generator pair attachment", self.log.getvalue())

    def test_missing_manifest_payload_reports_only_the_fixed_attachment_checkpoint(self):
        self.missing = True
        self.rejected()
        self.assertIn("Generator exporter attachment-validation failed\n", self.log.getvalue())

    def test_a_stale_destination_blocks_the_pair_and_removes_the_first_write(self):
        target = self.review / "generator-length-128.png"
        target.write_bytes(b"private")
        self.assertNotEqual(self.run_review(), 0)
        self.assertEqual(list(self.review.iterdir()), [target])
        self.assertEqual(target.read_bytes(), b"private")
        self.assertIn("Generator exporter image-write failed\n", self.log.getvalue())

    def test_only_one_exact_successful_manifest_attachment_can_supply_the_pair(self):
        for transform in (
            lambda items: items[:1], lambda items: items + items[1:],
            lambda items: [items[1], {**items[0], "exportedFileName": "PAIR.JSON"}],
            lambda items: [{**items[1], "isAssociatedWithFailure": True}],
            lambda items: [{**items[1], "exportedFileName": "../pair.json"}],
            lambda items: [{**items[1], "suggestedHumanReadableName": items[1]["suggestedHumanReadableName"] + ".png"}],
        ):
            self.transform = transform
            self.rejected()

    def test_revision_run_attempt_phone_and_case_cannot_be_mixed(self):
        for key, stale in (
            ("GITHUB_RUN_ID", "999"), ("GITHUB_RUN_ATTEMPT", "1"), ("GITHUB_SHA", "b" * 40),
            ("PRIMARY", "22222222-2222-2222-2222-222222222222"),
        ):
            with patch.dict(os.environ, {key: stale}):
                other = capture.binding()
                self.rejected()
            with patch.dict(self.pair[1], binding=other):
                self.rejected()
        with patch.dict(os.environ, PRIMARY_WIDTH="440"):
            self.rejected()
        self.case = widths.SLIDER_CASE
        self.rejected()

    def test_failed_duplicate_or_contradictory_case_cannot_export_even_a_valid_pair(self):
        case, = self.bundle["children"]
        for change in (
            {"result": "Failed"}, {"result": "Skipped"}, {"nodeIdentifier": widths.SLIDER_CASE},
            {"children": [{"nodeType": "Failure Message", "name": "private"}]},
        ):
            with patch.dict(case, change):
                self.rejected()
        with patch.dict(self.bundle, children=[case, case]):
            self.rejected()
        with patch.dict(self.device, modelName="iPhone 17 Pro Max"):
            self.rejected()
        self.assertIn("Generator exporter eligibility failed\n", self.log.getvalue())
        self.assertNotIn("Generator exporter attachment-export started", self.log.getvalue())

    def test_missing_reordered_or_substituted_controls_and_child_failure_cannot_publish_either_image(self):
        low, high = self.pair
        for pair in ([low], [high, low], [low, low], [low, high, high], [low, {**high, "stepper": None}]):
            with patch.object(self, "pair", pair):
                self.rejected()
        self.payload = json.dumps([low, low]).encode()
        self.rejected()
        self.payload = None
        self.missing = True
        self.rejected()
        self.missing = False
        self.error = subprocess.CalledProcessError(65, "private")
        self.rejected()


class AttachmentTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.output = io.StringIO()
        report = patch("hosted_apple.report", self.output.write)
        report.start()
        self.addCleanup(report.stop)
        self.suffix = "_0_BCF7BE1B-06FD-4D53-B1AE-0227DBB4B0E6.png"
        self.case = "iOSFilterBarEdgeTests/testFirstChipRestsInsetFromTheListCardLikeBefore()"
        self.good = {
            "suggestedHumanReadableName": "review-filter-bar-rest.png",
            "exportedFileName": "sample.png",
            "isAssociatedWithFailure": False,
        }
        (self.root / "sample.png").write_bytes(b"\x89PNG\r\n\x1a\n")
        (self.root / "link.png").symlink_to(self.root / "sample.png")

    def selected(self, case, *attachments):
        manifest = [{"testIdentifier": case, "attachments": list(attachments)}]
        (self.root / "manifest.json").write_text(json.dumps(manifest))
        return apple.select_capture(self.root, self.case, "filter-bar-rest")

    def test_only_exact_test_and_capture_pair_is_eligible(self):
        original = {**self.good, "suggestedHumanReadableName": "filter-bar-rest.png", "exportedFileName": "full.png"}
        self.assertEqual(self.selected(self.case, original, self.good), self.root / "sample.png")
        with self.assertRaises(ValueError):
            self.selected(self.case, original)
        with self.assertRaises(ValueError):
            self.selected(self.case, self.good, self.good)
        with self.assertRaises(ValueError):
            self.selected("Generator/testOther()", self.good)

    def test_xcode_indexed_names_bind_both_strips_to_their_own_case(self):
        for name, case in apple.capture_cases(apple.ui_cases()).items():
            with self.subTest(name=name):
                original = {"suggestedHumanReadableName": name + self.suffix, "exportedFileName": "full.png"}
                filename = "20568501-623A-4694-AC80-A9A2416B2A26.png"
                item = {
                    **self.good,
                    "suggestedHumanReadableName": f"review-{name}{self.suffix}",
                    "exportedFileName": filename,
                    "deviceName": "private",
                }
                manifest = [{"testIdentifier": case, "attachments": [original, item]}]
                self.assertEqual(apple.capture_filename(manifest, case, name), filename)
                with self.assertRaises(apple.EvidenceError):
                    apple.capture_filename(manifest * 2, case, name)
                with self.assertRaises(apple.EvidenceError):
                    apple.capture_filename(manifest, "Other/testPrivate()", name)
        self.assertIn("indexed=1", self.output.getvalue())
        self.assertNotIn("private", self.output.getvalue())
        self.assertNotIn(self.suffix, self.output.getvalue())

    def test_rejects_ambiguous_and_failed_indexed_attachments(self):
        item = {**self.good, "suggestedHumanReadableName": "review-filter-bar-rest" + self.suffix}
        self.assertEqual(self.selected(self.case, item), self.root / "sample.png")
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, {**self.good, "exportedFileName": "another.png"}, item)
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, {**item, "suggestedHumanReadableName": "review-filter-bar-scrolled" + self.suffix})
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, item, {**self.good, "suggestedHumanReadableName": "private"})
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, {**item, "isAssociatedWithFailure": True})
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, {**item, "exportedFileName": "../sample.png"})

    def test_unknown_suffixes_are_rejected_with_bounded_diagnostics(self):
        for suffix in ("_0_private.png", "_x" + self.suffix[2:], self.suffix + ".png", "-private" + self.suffix):
            item = {**self.good, "suggestedHumanReadableName": "review-filter-bar-rest" + suffix}
            with self.subTest(suffix=suffix), self.assertRaises(apple.EvidenceError):
                self.selected(self.case, item)
        with self.assertRaises(apple.EvidenceError):
            self.selected(self.case, *([item] * 100))
        self.assertIn("attachments=99+ exact=0 indexed=0 unknown_suffix=99+", self.output.getvalue())
        self.assertNotIn("private", self.output.getvalue())

    def test_rejects_recordings_failure_attachments_links_and_path_traversal(self):
        for change in (
            {"exportedFileName": "link.png"},
            {"exportedFileName": "../sample.png"},
            {"exportedFileName": "movie.mp4"},
            {"suggestedHumanReadableName": "review-filter-bar-rest-secret.png"},
            {"isAssociatedWithFailure": True},
        ):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.selected(self.case, {**self.good, **change})
        (self.root / "sample.png").write_bytes(b"private value")
        with self.assertRaises(ValueError):
            self.selected(self.case, self.good)
