import unittest

from verify_walkthrough import CASE, SUITE, require_result, require_target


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
        ]:
            with self.assertRaises(ValueError):
                require_target({**target, key: changed}, target["EnvironmentVariables"])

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
