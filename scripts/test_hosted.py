import io
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.outputs = Path(directory.name) / "outputs"
        environment = patch.dict(os.environ, GITHUB_OUTPUT=str(self.outputs))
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

    def check_review(self, status, eligible):
        self.outputs.write_text("")
        with patch("hosted_apple.subprocess.run") as run:
            run.return_value.stdout = json.dumps({"testNodes": self.tests})
            code = apple.finish("RealCoffeeiOS", Path("synthetic"), status)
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

    def test_primary_shares_one_private_result_and_retains_filtered_review(self):
        result = self.outputs.parent / "RealCoffeeiOS.xcresult"
        generator = next(case for case in self.tests[-1]["children"] if case["nodeIdentifier"] in widths.REQUIRED)
        for code, valid, expected in ((0, True, 0), (65, False, 65), (0, False, 1)):
            generator["result"] = "Failed" if code else "Passed"
            self.outputs.write_text("")
            with (
                self.subTest(code=code, valid=valid),
                patch.dict(os.environ, RUNNER_TEMP=str(self.outputs.parent)),
                patch("generator_widths.report", return_value=(valid, 402)) as report,
                patch("subprocess.run") as commands,
            ):
                tests = json.dumps({"testNodes": self.tests})
                commands.side_effect = [
                    subprocess.CompletedProcess([], code, b"private"),
                    subprocess.CompletedProcess([], 0, tests),
                ]
                self.assertEqual(apple.run("RealCoffeeiOS", "phone"), expected)
                self.assertEqual(commands.call_count, 2)
                command, collector = [call.args[0] for call in commands.call_args_list]
                self.assertEqual(command[command.index("-resultBundlePath") + 1], result)
                self.assertEqual(collector[-1], result)
                self.assertIn("xcodebuild", command)
                self.assertFalse(any(str(arg).startswith("-only-testing:") for arg in command))
                self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")
                self.assertEqual(command[command.index("-jobs") + 1], "2")
                report.assert_called_once_with(result, self.ui, True, b"private")
                self.assertEqual(set(self.outputs.read_text().splitlines()), {"review=true", "width=402"})
        self.assertNotIn("private", self.output.getvalue())

    def test_secondary_checks_width_and_exit_without_changing_review(self):
        self.outputs.write_text("review=true\nwidth=402\n")
        primary = "11111111-1111-1111-1111-111111111111"
        secondary = "22222222-2222-2222-2222-222222222222"
        for code, valid, first, second, expected in (
            (0, True, "402", 440, 0), (65, False, "402", 440, 65), (124, False, "402", None, 124),
            (0, True, "402", 402, 1), (0, True, "", 440, 1), (0, False, "402", 440, 1),
        ):
            with (
                self.subTest(code=code, valid=valid, first=first, second=second),
                patch.dict(os.environ, PRIMARY=primary, SECONDARY=secondary, PRIMARY_WIDTH=first),
                patch("generator_widths.prepare_secondary") as prepare,
                patch("generator_widths.report", return_value=(valid, second)) as report,
                patch("subprocess.run", return_value=subprocess.CompletedProcess([], code, b"private")) as build,
            ):
                self.assertEqual(widths.main(), expected)
                prepare.assert_called_once_with(primary, secondary)
                build.assert_called_once()
                command = build.call_args.args[0]
                self.assertIn(f"id={secondary}", command)
                self.assertIn("-only-testing:RealCoffeeiOSUITests/iOSGeneratorStableLayoutTests", command)
                result = command[command.index("-resultBundlePath") + 1]
                self.assertFalse(result.exists())
                report.assert_called_once_with(result, widths.REQUIRED, False, b"private")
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
                patch.dict(os.environ, RUNNER_TEMP=str(self.outputs.parent)),
                patch("subprocess.run") as commands,
            ):
                commands.side_effect = [
                    subprocess.CompletedProcess([], code),
                    subprocess.CompletedProcess([], 0, json.dumps({"testNodes": [kit]})),
                ]
                self.assertEqual(apple.run("RealCoffeeKit", "phone"), code or 1)
                command = commands.call_args_list[0].args[0]
                self.assertEqual(command[command.index("-parallel-testing-enabled") + 1], "NO")
                self.assertEqual(command[command.index("-jobs") + 1], "2")
                self.assertEqual(self.outputs.read_text(), "kit_command_passed=true\n" if code == 0 else "")
        self.assertNotIn("private", self.output.getvalue())

    def test_kit_allows_the_five_live_skips(self):
        kit = self.kit_bundle()
        apple.check_results("RealCoffeeKit", [kit])
        self.assertIn("RealCoffeeKitTests passed 1, skipped 5, other 0", self.output.getvalue())
        cases = kit["children"]
        kit["children"] = [cases[0], {"nodeType": "Test Suite", "result": "Skipped", "children": cases[1:]}]
        apple.check_results("RealCoffeeKit", [kit])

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
            with self.subTest(category=category), patch("subprocess.run") as run:
                run.return_value.stdout = json.dumps({"testNodes": [kit]})
                for code in (0, 65, 124):
                    self.assertEqual(apple.finish("RealCoffeeKit", Path("kit"), code), code or 1)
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
        with patch("hosted_apple.subprocess.run") as run, patch("hosted_apple.report") as report:
            run.return_value.stdout = json.dumps({"testNodes": [kit]})
            for status in (0, 65, 124):
                with self.subTest(status=status):
                    report.reset_mock()
                    self.assertEqual(apple.finish("RealCoffeeKit", Path("synthetic"), status), status or 1)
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
        with patch("hosted_apple.subprocess.run") as run, patch("hosted_apple.captures") as captures:
            run.return_value.stdout = json.dumps({"testNodes": self.tests})
            with patch("sys.stdout", new_callable=io.StringIO) as log:
                self.assertEqual(apple.finish("RealCoffeeiOS", Path("failed"), 65, console), 65)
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
        with patch("hosted_apple.subprocess.run") as run, patch("hosted_apple.captures") as captures:
            run.return_value.stdout = json.dumps({"testNodes": self.tests})
            self.assertEqual(apple.finish("RealCoffeeiOS", Path("failed"), 65), 65)
            captures.assert_not_called()

    def test_collection_preserves_failed_command_even_when_results_are_missing(self):
        with patch("hosted_apple.collect", side_effect=FileNotFoundError("private value")):
            self.assertEqual(apple.finish("RealCoffeeiOS", Path("missing"), 65), 65)
            self.assertNotEqual(apple.finish("RealCoffeeiOS", Path("missing"), 0), 0)
        self.assertNotIn("private value", self.output.getvalue())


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
