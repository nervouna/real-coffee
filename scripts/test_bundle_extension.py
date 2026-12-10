import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
import zipfile

SCRIPT = pathlib.Path(__file__).resolve().parent / "bundle_extension.py"
FILES = {
    "manifest.json": json.dumps({"manifest_version": 3, "key": "abc"}),
    "background.js": "x",
    "wasm/rc_wasm.wasm": "wasm",
}


class BundleExtensionTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.tmp = pathlib.Path(self.tmp_obj.name)
        self.dist = self.tmp / "dist"
        self.dest = self.tmp / "Resources" / "ChromeExtension"
        for name, content in FILES.items():
            self.write(self.dist, name, content)

    def write(self, root: pathlib.Path, name: str, content: str) -> None:
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")

    def run_script(self, *args: object) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *map(str, args)],
            capture_output=True,
            text=True,
        )

    def make_zip(self, files: dict[str, str]) -> pathlib.Path:
        path = self.tmp / "extension.zip"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr("wasm/", "")
            for name, content in files.items():
                archive.writestr(name, content)
        return path

    def test_copy_places_every_file(self) -> None:
        res = self.run_script("copy", self.dist, self.dest)
        self.assertEqual(res.returncode, 0, res.stderr)
        for name, content in FILES.items():
            self.assertEqual((self.dest / name).read_text(encoding="utf-8"), content)

    def test_copy_replaces_stale_files(self) -> None:
        self.write(self.dest, "stale.js", "old")
        self.assertEqual(self.run_script("copy", self.dist, self.dest).returncode, 0)
        self.assertFalse((self.dest / "stale.js").exists())

    def test_copy_fails_naming_missing_dist(self) -> None:
        missing = self.tmp / "nope" / "dist"
        res = self.run_script("copy", missing, self.dest)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(str(missing), res.stderr)
        self.assertFalse(self.dest.exists())

    def test_copy_fails_naming_dist_without_manifest(self) -> None:
        (self.dist / "manifest.json").unlink()
        res = self.run_script("copy", self.dist, self.dest)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(str(self.dist / "manifest.json"), res.stderr)

    def test_copy_fails_without_key(self) -> None:
        for manifest in ({"manifest_version": 3}, {"key": ""}, {"key": 5}):
            with self.subTest(manifest=manifest):
                self.write(self.dist, "manifest.json", json.dumps(manifest))
                res = self.run_script("copy", self.dist, self.dest)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("key", res.stderr)
                self.assertFalse(self.dest.exists())

    def test_copy_fails_on_unparseable_manifest(self) -> None:
        self.write(self.dist, "manifest.json", "{")
        self.assertNotEqual(self.run_script("copy", self.dist, self.dest).returncode, 0)

    def test_failed_copy_removes_stale_bundle(self) -> None:
        self.write(self.dest, "manifest.json", "old")
        (self.dist / "manifest.json").unlink()
        self.assertNotEqual(self.run_script("copy", self.dist, self.dest).returncode, 0)
        self.assertFalse(self.dest.exists())

    def test_verify_passes_when_files_match(self) -> None:
        self.run_script("copy", self.dist, self.dest)
        res = self.run_script("verify", self.dest, self.make_zip(FILES))
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_verify_fails_on_changed_file(self) -> None:
        self.run_script("copy", self.dist, self.dest)
        self.write(self.dest, "background.js", "tampered")
        res = self.run_script("verify", self.dest, self.make_zip(FILES))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("background.js", res.stderr)

    def test_verify_fails_on_missing_file(self) -> None:
        self.run_script("copy", self.dist, self.dest)
        (self.dest / "background.js").unlink()
        res = self.run_script("verify", self.dest, self.make_zip(FILES))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("background.js", res.stderr)

    def test_verify_fails_on_extra_file(self) -> None:
        self.run_script("copy", self.dist, self.dest)
        self.write(self.dest, "extra.js", "x")
        res = self.run_script("verify", self.dest, self.make_zip(FILES))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("extra.js", res.stderr)

    def test_verify_fails_when_directory_missing(self) -> None:
        res = self.run_script("verify", self.dest, self.make_zip(FILES))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn(str(self.dest), res.stderr)

    def test_usage_error(self) -> None:
        self.assertNotEqual(self.run_script("copy").returncode, 0)
        self.assertNotEqual(self.run_script("bogus", "a", "b").returncode, 0)


if __name__ == "__main__":
    unittest.main()
