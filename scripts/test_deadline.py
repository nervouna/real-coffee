import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "deadline"


def pid_alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


class DeadlineTests(unittest.TestCase):
    def test_exit_code_passes_through_on_success(self):
        res = subprocess.run(
            [str(SCRIPT_PATH), "30", "--", "sh", "-c", "exit 3"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(res.returncode, 3)

    def test_rejects_missing_separator(self):
        res = subprocess.run(
            [str(SCRIPT_PATH), "30", "sleep", "1"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertEqual(res.returncode, 2)

    def test_timeout_kills_process_group_and_exits_124(self):
        with tempfile.TemporaryDirectory() as tmp:
            self_pid_file = Path(tmp) / "self.pid"
            child_pid_file = Path(tmp) / "child.pid"
            script = (
                'echo $$ > "${SELF_PID_FILE}"; '
                "sleep 30 & "
                'echo $! > "${CHILD_PID_FILE}"; '
                "wait"
            )
            env = dict(os.environ)
            env["SELF_PID_FILE"] = str(self_pid_file)
            env["CHILD_PID_FILE"] = str(child_pid_file)

            start = time.monotonic()
            res = subprocess.run(
                [str(SCRIPT_PATH), "1", "--", "sh", "-c", script],
                capture_output=True,
                text=True,
                env=env,
                timeout=25,
            )
            elapsed = time.monotonic() - start

            self.assertEqual(res.returncode, 124)
            self.assertLess(elapsed, 11)

            self_pid = int(self_pid_file.read_text().strip())
            child_pid = int(child_pid_file.read_text().strip())
            time.sleep(0.5)
            self.assertFalse(pid_alive(self_pid))
            self.assertFalse(pid_alive(child_pid))

    def test_sigkill_escalation_reaches_a_child_ignoring_sigterm(self):
        with tempfile.TemporaryDirectory() as tmp:
            child_pid_file = Path(tmp) / "child.pid"
            script = (
                "trap '' TERM; "
                'echo $$ > "${CHILD_PID_FILE}"; '
                "sleep 30"
            )
            env = dict(os.environ)
            env["CHILD_PID_FILE"] = str(child_pid_file)

            start = time.monotonic()
            res = subprocess.run(
                [str(SCRIPT_PATH), "1", "--", "sh", "-c", script],
                capture_output=True,
                text=True,
                env=env,
                timeout=30,
            )
            elapsed = time.monotonic() - start

            self.assertEqual(res.returncode, 124)
            self.assertGreater(elapsed, 9)
            self.assertLess(elapsed, 20)

            child_pid = int(child_pid_file.read_text().strip())
            time.sleep(0.5)
            self.assertFalse(pid_alive(child_pid))


if __name__ == "__main__":
    unittest.main()
