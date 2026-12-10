import hashlib
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "sparkle-sign.sh"
GOOD_LINE = 'sparkle:edSignature="c2ln" length="5"'


class SparkleSignTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        self.dmg = self.dir / "App.dmg"
        self.dmg.write_bytes(b"hello")
        self.sparkle = Path(str(self.dmg) + ".sparkle")
        self.args_file = self.dir / "args.txt"

    def stub(self, body):
        path = self.dir / "sign_update"
        path.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" > '{self.args_file}'\n{body}\n")
        path.chmod(0o755)
        return path

    def run_script(self, sign_update, extra_env=None, digest=None):
        env = dict(os.environ)
        env.pop("SPARKLE_ED_KEY_FILE", None)
        env["SPARKLE_SIGN_DEADLINE_SECONDS"] = "2"
        env.update(extra_env or {})
        if digest is None:
            digest = hashlib.sha256(Path(sign_update).read_bytes()).hexdigest() if Path(sign_update).exists() else "0" * 64
        return subprocess.run(
            [str(SCRIPT_PATH), str(self.dmg), str(sign_update), digest],
            capture_output=True,
            text=True,
            env=env,
            timeout=60,
        )

    def assert_none(self, res, reason):
        self.assertEqual(res.returncode, 0)
        self.assertIn(f"Sparkle signature: none ({reason}", res.stdout)
        self.assertFalse(self.sparkle.exists())

    def test_good_line_is_written(self):
        res = self.run_script(self.stub(f"printf '%s\\n' '{GOOD_LINE}'"))
        self.assertEqual(res.returncode, 0)
        self.assertEqual(self.sparkle.read_text(), GOOD_LINE + "\n")

    def test_account_is_used_without_key_file(self):
        self.run_script(self.stub(f"printf '%s\\n' '{GOOD_LINE}'"))
        self.assertEqual(
            self.args_file.read_text().split(),
            [str(self.dmg), "--account", "io.damao.realcoffee"],
        )

    def test_key_file_is_used_when_set(self):
        self.run_script(
            self.stub(f"printf '%s\\n' '{GOOD_LINE}'"),
            {"SPARKLE_ED_KEY_FILE": "/some/key"},
        )
        self.assertEqual(
            self.args_file.read_text().split(),
            [str(self.dmg), "--ed-key-file", "/some/key"],
        )

    def test_garbage_output_leaves_no_file(self):
        res = self.run_script(self.stub("echo garbage"))
        self.assert_none(res, "unexpected sign_update output")

    def test_extra_line_leaves_no_file(self):
        res = self.run_script(self.stub(f"echo extra; printf '%s\\n' '{GOOD_LINE}'"))
        self.assert_none(res, "unexpected sign_update output")

    def test_nonzero_exit_leaves_no_file(self):
        res = self.run_script(self.stub(f"printf '%s\\n' '{GOOD_LINE}'; exit 4"))
        self.assert_none(res, "sign_update failed with status 4")

    def test_timeout_leaves_no_file(self):
        res = self.run_script(self.stub("sleep 30"))
        self.assert_none(res, "sign_update failed with status")

    def test_missing_tool_leaves_no_file(self):
        res = self.run_script(self.dir / "absent")
        self.assert_none(res, "sign_update not found")

    def test_digest_mismatch_does_not_execute_tool(self):
        marker = self.dir / "executed"
        tool = self.stub(f"touch '{marker}'; printf '%s\\n' '{GOOD_LINE}'")
        res = self.run_script(tool, digest="0" * 64)
        self.assert_none(res, "sign_update digest mismatch")
        self.assertFalse(marker.exists())
        self.assertFalse(self.args_file.exists())

    def test_stale_file_is_removed_on_failure(self):
        self.sparkle.write_text("stale\n")
        res = self.run_script(self.stub("exit 1"))
        self.assert_none(res, "sign_update failed with status 1")


if __name__ == "__main__":
    unittest.main()
