import json
import os
import subprocess
import unittest
import urllib.request
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "vw-test.sh"


class VaultwardenHarnessTests(unittest.TestCase):
    def setUp(self):
        self.container_name = os.environ.get("RC_VW_CONTAINER", "real-coffee-vw-test")
        self.port = os.environ.get("RC_VW_PORT", "18080")
        self.expected_url = f"http://127.0.0.1:{self.port}"

    def tearDown(self):
        if SCRIPT_PATH.exists():
            subprocess.run(
                [str(SCRIPT_PATH), "down"],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=False,
            )

    def run_harness(self, *args):
        return subprocess.run(
            [str(SCRIPT_PATH), *args],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        )

    def test_reset_status_endpoints_and_down(self):
        reset_res = self.run_harness("reset")
        reset_data = json.loads(reset_res.stdout.strip())
        self.assertEqual(reset_data["status"], "running")
        self.assertEqual(reset_data["container"], self.container_name)
        url = reset_data["url"]
        self.assertEqual(url, self.expected_url)

        with urllib.request.urlopen(f"{url}/alive", timeout=5) as resp:
            self.assertEqual(resp.status, 200)

        with urllib.request.urlopen(f"{url}/api/config", timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            config_data = json.loads(resp.read().decode("utf-8"))
        self.assertIn("version", config_data)

        status_res = self.run_harness("status")
        status_data = json.loads(status_res.stdout.strip())
        self.assertEqual(status_data["status"], "running")
        self.assertEqual(status_data["url"], url)
        self.assertEqual(status_data["container"], self.container_name)

        up_res = self.run_harness("up")
        up_data = json.loads(up_res.stdout.strip())
        self.assertEqual(up_data["status"], "running")
        self.assertEqual(up_data["url"], url)
        self.assertEqual(up_data["container"], self.container_name)

        down_res = self.run_harness("down")
        down_data = json.loads(down_res.stdout.strip())
        self.assertEqual(down_data["status"], "stopped")
        self.assertEqual(down_data["container"], self.container_name)

        after_status_res = self.run_harness("status")
        after_status_data = json.loads(after_status_res.stdout.strip())
        self.assertEqual(after_status_data["status"], "stopped")
        self.assertEqual(after_status_data["url"], self.expected_url)
        self.assertEqual(after_status_data["container"], self.container_name)

        ls_res = subprocess.run(
            ["container", "ls", "--all", "-q"],
            capture_output=True,
            text=True,
            check=True,
        )
        containers = [line.strip() for line in ls_res.stdout.splitlines() if line.strip()]
        self.assertNotIn(self.container_name, containers)

        down_again_res = self.run_harness("down")
        down_again_data = json.loads(down_again_res.stdout.strip())
        self.assertEqual(down_again_data["status"], "stopped")
        self.assertEqual(down_again_data["container"], self.container_name)


if __name__ == "__main__":
    unittest.main()
