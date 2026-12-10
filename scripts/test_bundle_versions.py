import pathlib
import plistlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "bundle_versions.py"
BUNDLES = (
    "",
    "Contents/PlugIns/RealCoffeeAutoFill.appex",
    "Contents/Helpers/RealCoffeeNativeMessagingHost.app",
)


class BundleVersionsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.app = pathlib.Path(self.tmp_obj.name) / "RealCoffee.app"
        for bundle in BUNDLES:
            self.write(bundle, "7")

    def write(self, bundle: str, version: object) -> None:
        directory = self.app / bundle / "Contents"
        directory.mkdir(parents=True, exist_ok=True)
        with (directory / "Info.plist").open("wb") as handle:
            plistlib.dump({"CFBundleVersion": version}, handle)

    def run_script(self, number: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(SCRIPT), str(self.app), number],
            capture_output=True,
            text=True,
        )

    def test_matching_bundles_pass(self) -> None:
        self.assertEqual(self.run_script("7").returncode, 0)

    def test_each_bundle_with_another_number_fails(self) -> None:
        for bundle in BUNDLES:
            with self.subTest(bundle=bundle or "app"):
                self.write(bundle, "1")
                res = self.run_script("7")
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("CFBundleVersion", res.stderr)
                self.write(bundle, "7")

    def test_number_that_differs_from_every_bundle_fails(self) -> None:
        self.assertNotEqual(self.run_script("8").returncode, 0)

    def test_missing_bundle_or_key_fails(self) -> None:
        plist = self.app / BUNDLES[1] / "Contents" / "Info.plist"
        plist.unlink()
        self.assertNotEqual(self.run_script("7").returncode, 0)
        with plist.open("wb") as handle:
            plistlib.dump({}, handle)
        self.assertNotEqual(self.run_script("7").returncode, 0)

    def test_non_string_version_fails(self) -> None:
        self.write("", 7)
        self.assertNotEqual(self.run_script("7").returncode, 0)


if __name__ == "__main__":
    unittest.main()
