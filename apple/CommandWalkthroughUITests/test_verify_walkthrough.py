import contextlib
import io
import json
import plistlib
import tempfile
import unittest
from pathlib import Path

from verify_walkthrough import CASE, IDENTIFIER, SUITE, failure_kind, require_result, require_target, require_test_bundle, verify


class WalkthroughEvidenceTests(unittest.TestCase):
    def test_automatic_capture_and_other_hosts_are_rejected(self):
        target = {
            "BlueprintName": SUITE,
            "IsUITestBundle": True,
            "SystemAttachmentLifetime": "keepNever",
            "PreferredScreenCaptureFormat": "screenshots",
            "EnvironmentVariables": {"RC_COMMAND_INPUT": "enabled"},
        }
        require_target(target, target["EnvironmentVariables"])
        for key, changed in [
            ("BlueprintName", "Unrelated"), ("IsUITestBundle", False),
            ("PreferredScreenCaptureFormat", "screenRecording"),
            ("SystemAttachmentLifetime", "deleteOnSuccess"), ("EnvironmentVariables", {}),
            ("UseDestinationArtifacts", True), ("TestBundleDestinationRelativePath", "other"),
        ]:
            with self.assertRaises(ValueError):
                require_target({**target, key: changed}, target["EnvironmentVariables"])

    def test_only_the_built_runner_plugin_can_execute(self):
        with tempfile.TemporaryDirectory() as directory:
            products = Path(directory).resolve()
            runner = products / "Debug" / f"{SUITE}-Runner.app"
            plugin = f"Contents/PlugIns/{SUITE}.xctest"
            bundle = runner / plugin
            binary = bundle / "Contents/MacOS" / SUITE
            binary.parent.mkdir(parents=True)
            binary.touch()
            info = bundle / "Contents/Info.plist"
            metadata = {"CFBundleIdentifier": f"{IDENTIFIER}.tests", "CFBundleExecutable": SUITE}
            info.write_bytes(plistlib.dumps(metadata))
            target = {"TestBundlePath": f"__TESTHOST__/{plugin}"}
            require_test_bundle(target, products)
            require_test_bundle({"TestBundlePath": f"__TESTROOT__/Debug/{runner.name}/{plugin}"}, products)
            for path in ("", "__TESTHOST__/Other.xctest", f"__TESTROOT__/Debug/{plugin}"):
                with self.assertRaises(ValueError):
                    require_test_bundle({"TestBundlePath": path}, products)
            for key in metadata:
                info.write_bytes(plistlib.dumps({**metadata, key: "other"}))
                with self.assertRaises(ValueError):
                    require_test_bundle(target, products)
            info.write_bytes(plistlib.dumps(metadata))
            other = products / "other"
            binary.rename(other)
            binary.symlink_to(other)
            with self.assertRaises(ValueError):
                require_test_bundle(target, products)

    def test_execution_failures_report_categories_without_log_text(self):
        for line, kind in [
            ("Test exceeded execution time allowance of 180s", "timeout"),
            ("Test process unexpectedly exited", "process"),
            ("Multiple matching elements", "input"),
            ("XCTAssertTrue failed", "assertion"),
            ("Private text", "other"),
        ]:
            self.assertEqual(failure_kind(line), kind)

    def test_failure_reports_only_recognized_categories_and_stages(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for category, stage in [("receipt", "ready"), ("other", "unrecognized")]:
                (root / "failure").write_text(json.dumps(category))
                (root / "stage").write_text(json.dumps(stage))
                output = io.StringIO()
                with self.assertRaises(ValueError), contextlib.redirect_stdout(output):
                    verify(root, "0")
                expected = []
                if category == "receipt":
                    expected = ["Command input stopped at receipt check", "Command input stage ready"]
                self.assertEqual(output.getvalue().splitlines(), expected)

    def test_single_current_case_must_pass_on_the_requested_destination(self):
        case = {"nodeType": "Test Case", "nodeIdentifier": CASE, "result": "Passed"}
        bundle = {"nodeType": "UI test bundle", "name": SUITE, "result": "Passed", "children": [case]}
        destination = {
            "device": {"platform": "macOS", "architecture": "arm64"},
            "passedTests": 1, "failedTests": 0, "skippedTests": 0, "expectedFailures": 0,
        }
        summary = {
            "result": "Passed", "totalTestCount": 1, "passedTests": 1, "failedTests": 0,
            "skippedTests": 0, "expectedFailures": 0, "devicesAndConfigurations": [destination],
        }
        require_result([bundle], summary)
        for children in [
            [], [case, case], [{**case, "result": "Skipped"}], [{**case, "nodeIdentifier": "Other"}],
            [case, {"nodeType": "Failure Message"}],
        ]:
            with self.assertRaises(ValueError):
                require_result([{**bundle, "children": children}], summary)
        for key, changed in [
            ("failedTests", 1), ("skippedTests", 1), ("totalTestCount", 2),
            ("devicesAndConfigurations", [destination, destination]),
            ("devicesAndConfigurations", [{**destination, "skippedTests": 1}]),
            ("devicesAndConfigurations", [{**destination, "device": {"platform": "iOS", "architecture": "arm64"}}]),
        ]:
            with self.assertRaises(ValueError):
                require_result([bundle], {**summary, key: changed})


if __name__ == "__main__":
    unittest.main()
