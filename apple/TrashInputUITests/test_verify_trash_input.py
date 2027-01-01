import io
import json
import plistlib
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

import verify_trash_input as check


class TrashInputVerification(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name).resolve() / "rc-trash.12.3.abcdefgh"
        self.root.mkdir(mode=0o700)
        self.env = {
            "RUNNER_TEMP": str(self.root.parent), "RC_TRASH_ROOT": str(self.root),
            "GITHUB_RUN_ID": "12", "GITHUB_RUN_ATTEMPT": "3",
        }

    def test_directory_is_private_and_bound_to_this_attempt(self):
        self.assertEqual(check.directory(self.env), self.root)
        for key in ["GITHUB_RUN_ID", "GITHUB_RUN_ATTEMPT"]:
            with self.assertRaises(ValueError):
                check.directory({**self.env, key: "4"})
        self.root.chmod(0o755)
        with self.assertRaises(ValueError):
            check.directory(self.env)

    def test_rejects_substitution_selection_and_capture(self):
        target = {
            "BlueprintName": check.SUITE, "IsUITestBundle": True, "EnvironmentVariables": self.env,
            "SystemAttachmentLifetime": "keepNever", "PreferredScreenCaptureFormat": "screenshots",
        }
        check.check_target(target, self.env)
        for key, value in [
            ("BlueprintName", "Other"), ("UseDestinationArtifacts", True),
            ("TestBundleDestinationRelativePath", "other"), ("EnvironmentVariables", {}),
            ("SkipTestIdentifiers", [check.CASE]), ("OnlyTestIdentifiers", [check.CASE]),
            ("SystemAttachmentLifetime", "deleteOnSuccess"), ("PreferredScreenCaptureFormat", "screenRecording"),
        ]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                check.check_target({**target, key: value}, self.env)

    def test_binary_must_belong_to_the_current_fixture(self):
        app = self.root / "TrashInputHost.app"
        folder = app / "Contents/MacOS"
        folder.mkdir(parents=True)
        info = {"CFBundleExecutable": check.HOST, "CFBundleIdentifier": check.IDENTIFIER}
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        binary = folder / check.HOST
        binary.touch()
        check.check_binary(app, app, check.HOST, check.IDENTIFIER)
        with self.assertRaises(ValueError):
            check.check_binary(app, app, check.HOST, "other")
        other = binary.rename(folder / "other")
        binary.symlink_to(other)
        with self.assertRaises(ValueError):
            check.check_binary(app, app, check.HOST, check.IDENTIFIER)

    def test_requires_complete_steps_and_one_exact_case(self):
        counts = {"passedTests": 1, "skippedTests": 0, "expectedFailures": 0, "failedTests": 0}
        device = {"platform": "macOS", "architecture": "arm64"}
        destination = {"device": device, **counts}
        summary = {"result": "Passed", "totalTestCount": 1, "devicesAndConfigurations": [destination], **counts}
        case = {"nodeType": "Test Case", "nodeIdentifier": check.CASE, "result": "Passed"}
        bundle = {"nodeType": "UI test bundle", "name": check.SUITE, "children": [case], "result": "Passed"}
        checks = self.root / "checks"
        checks.mkdir()
        for name in check.CHECKS:
            (checks / name).touch()
        with patch.object(check, "results", side_effect=[{"testNodes": [bundle]}, summary]):
            check.verify(self.root, "0")
        with self.assertRaises(ValueError):
            check.require_pass([bundle], {**summary, "skippedTests": 1})
        with self.assertRaises(ValueError):
            check.require_pass([{**bundle, "children": [case, case]}], summary)
        with self.assertRaises(ValueError):
            check.require_pass([{**bundle, "children": [{**case, "nodeIdentifier": "Other"}]}], summary)
        for name in check.CHECKS:
            path = checks / name
            path.unlink()
            with self.subTest(name=name), self.assertRaises(ValueError):
                check.verify(self.root, "0")
            path.touch()

    def test_control_diagnostics_only_report_fixed_failure_names(self):
        (self.root / "test.log").touch()
        (self.root / "checks").mkdir()
        allowed = [
            "rowMissing", "rowAmbiguous", "rowChanged", "rowLabel", "rowDisabled", "rowBounds",
            "tableMissing", "tableAmbiguous", "tableDisabled", "tableHidden", "tableChanged", "hitPoint",
            "ambiguous", "missing", "hidden", "disabled", "bounds", "changed",
        ]
        unknown = ["unlisted", "rowLabel unexpected payload", "changed\nunexpected payload", ["unexpected payload"]]
        for category in allowed + unknown:
            (self.root / "failure").write_text(json.dumps(category))
            messages = io.StringIO()
            with self.subTest(category=category), redirect_stdout(messages), self.assertRaises(ValueError):
                check.verify(self.root, "1")
            lines = messages.getvalue().splitlines()
            expected = ["Missing or invalid trash input checkpoint guarded"]
            if category in allowed:
                expected.insert(0, f"Trash input stopped at {category} check")
            self.assertEqual(lines, expected)

    def test_only_reports_known_barriers_on_timeout(self):
        (self.root / "test.log").touch()
        (self.root / "checks").mkdir()
        for category, name, visible in [
            ("timeout", "rows", True), ("timeout", "unexpected payload", False), ("focus", "rows", False),
        ]:
            (self.root / "failure").write_text(json.dumps(category))
            (self.root / "barrier").write_text(json.dumps(name))
            messages = io.StringIO()
            with self.subTest(category=category, name=name), redirect_stdout(messages), self.assertRaises(ValueError):
                check.verify(self.root, "1")
            self.assertEqual("Trash input host waiting for rows" in messages.getvalue(), visible)
            self.assertNotIn("unexpected payload", messages.getvalue())


if __name__ == "__main__":
    unittest.main()
