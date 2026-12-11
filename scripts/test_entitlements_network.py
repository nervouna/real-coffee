import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "entitlements_network.py"
SANDBOX = "com.apple.security.app-sandbox"
NETWORK = "com.apple.security.network.client"


class EntitlementsNetworkTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.root = pathlib.Path(self.tmp_obj.name)

    def write(self, relative: str, entitlements: dict) -> None:
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as handle:
            plistlib.dump(entitlements, handle)

    def run_script(self) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.root)],
            capture_output=True,
            text=True,
        )

    def test_sandboxed_without_network_client_fails_naming_file(self) -> None:
        self.write("apple/Ext/Ext.entitlements", {SANDBOX: True})
        res = self.run_script()
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("apple/Ext/Ext.entitlements", res.stderr)

    def test_sandboxed_with_network_client_false_fails(self) -> None:
        self.write("apple/Ext/Ext.entitlements", {SANDBOX: True, NETWORK: False})
        self.assertNotEqual(self.run_script().returncode, 0)

    def test_sandboxed_with_network_client_passes(self) -> None:
        self.write("apple/Ext/Ext.entitlements", {SANDBOX: True, NETWORK: True})
        self.assertEqual(self.run_script().returncode, 0)

    def test_not_sandboxed_passes(self) -> None:
        self.write("apple/Ios/Ios.entitlements", {})
        self.write("apple/Off/Off.entitlements", {SANDBOX: False})
        self.assertEqual(self.run_script().returncode, 0)

    def test_only_offending_file_is_named(self) -> None:
        self.write("apple/Good/Good.entitlements", {SANDBOX: True, NETWORK: True})
        self.write("apple/Bad/Bad.entitlements", {SANDBOX: True})
        res = self.run_script()
        self.assertIn("apple/Bad/Bad.entitlements", res.stderr)
        self.assertNotIn("Good.entitlements", res.stderr)

    def test_nested_entitlements_are_scanned(self) -> None:
        self.write("apple/Packages/X/Sub/X.entitlements", {SANDBOX: True})
        self.assertNotEqual(self.run_script().returncode, 0)

    def test_unreadable_entitlements_fail(self) -> None:
        path = self.root / "apple/Bad/Bad.entitlements"
        path.parent.mkdir(parents=True)
        path.write_text("not a plist")
        self.assertNotEqual(self.run_script().returncode, 0)


if __name__ == "__main__":
    unittest.main()
