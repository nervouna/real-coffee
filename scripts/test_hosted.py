import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import hosted
import hosted_apple as apple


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
        app = bundle("RealCoffeeAppTests", *apple.WINDOW_CASES)
        autofill = bundle("RealCoffeeAutoFillTests", "AutoFill/testOne()")
        apple.check_results("RealCoffee", [app, autofill])
        app["children"].pop()
        with self.assertRaises(ValueError):
            apple.check_results("RealCoffee", [app, autofill])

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
        original = {**self.good, "suggestedHumanReadableName": "filter-bar-rest.png"}
        self.assertEqual(self.selected(self.case, original, self.good), self.root / "sample.png")
        with self.assertRaises(ValueError):
            self.selected(self.case, original)
        with self.assertRaises(ValueError):
            self.selected(self.case, self.good, self.good)
        with self.assertRaises(ValueError):
            self.selected("Generator/testOther()", self.good)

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
