import json
import os
import shutil
import stat
import subprocess
import tempfile
import unittest
import urllib.request
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "vw-test.sh"


def harness_env(**overrides):
    env = {k: v for k, v in os.environ.items() if not k.startswith("RC_VW_")}
    env.update(overrides)
    return env


class WorktreeDerivationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        stub_dir = self.tmp / "bin"
        stub_dir.mkdir()
        stub = stub_dir / "container"
        stub.write_text("#!/bin/sh\nexit 0\n")
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        self.stub_dir = stub_dir

    def checkout(self, name):
        root = self.tmp / name
        (root / "scripts").mkdir(parents=True)
        shutil.copy(SCRIPT_PATH, root / "scripts" / "vw-test.sh")
        return root

    def status(self, root, **overrides):
        env = harness_env(**overrides)
        env["PATH"] = f"{self.stub_dir}:{env['PATH']}"
        res = subprocess.run(
            [str(root / "scripts" / "vw-test.sh"), "status"],
            capture_output=True,
            text=True,
            check=True,
            env=env,
        )
        data = json.loads(res.stdout.strip())
        return data["container"], int(data["url"].rsplit(":", 1)[1])

    def test_different_checkouts_get_different_name_and_port(self):
        first = self.status(self.checkout("one"))
        second = self.status(self.checkout("two"))
        self.assertNotEqual(first[0], second[0])
        self.assertNotEqual(first[1], second[1])

    def test_same_checkout_is_stable(self):
        root = self.checkout("one")
        self.assertEqual(self.status(root), self.status(root))

    def test_default_is_not_the_shared_legacy_pair(self):
        name, port = self.status(self.checkout("one"))
        self.assertNotEqual(name, "real-coffee-vw-test")
        self.assertTrue(name.startswith("real-coffee-vw-"))
        self.assertNotEqual(port, 18080)

    def test_port_stays_in_the_derived_range(self):
        for index in range(20):
            _, port = self.status(self.checkout(f"wt{index}"))
            self.assertGreaterEqual(port, 20000)
            self.assertLess(port, 30000)

    def test_explicit_container_wins_and_port_still_derived(self):
        root = self.checkout("one")
        derived = self.status(root)
        name, port = self.status(root, RC_VW_CONTAINER="custom-vw")
        self.assertEqual(name, "custom-vw")
        self.assertEqual(port, derived[1])

    def test_explicit_port_wins_and_name_still_derived(self):
        root = self.checkout("one")
        derived = self.status(root)
        name, port = self.status(root, RC_VW_PORT="18080")
        self.assertEqual(port, 18080)
        self.assertEqual(name, derived[0])


class VaultwardenHarnessTests(unittest.TestCase):
    def setUp(self):
        status = json.loads(
            subprocess.run(
                [str(SCRIPT_PATH), "status"],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
        )
        self.container_name = status["container"]
        self.expected_url = status["url"]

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
