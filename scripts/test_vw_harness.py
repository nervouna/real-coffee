import base64
import hashlib
import http.client
import json
import os
import shutil
import socket
import stat
import subprocess
import tempfile
import unittest
import urllib.request
from pathlib import Path
from unittest import mock

import vw_docker
import vw_hosted


REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "scripts" / "vw-test.sh"
DOCKER = os.environ.get("RC_VW_BACKEND") == "docker"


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

        listing = ["container", "ls", "--all", "-q"]
        if DOCKER:
            listing = ["docker", "ps", "--all", "--format", "{{.Names}}"]
        ls_res = subprocess.run(
            listing,
            capture_output=True,
            text=True,
            check=True,
            timeout=30,
        )
        containers = [line.strip() for line in ls_res.stdout.splitlines() if line.strip()]
        self.assertNotIn(self.container_name, containers)

        down_again_res = self.run_harness("down")
        down_again_data = json.loads(down_again_res.stdout.strip())
        self.assertEqual(down_again_data["status"], "stopped")
        self.assertEqual(down_again_data["container"], self.container_name)


@unittest.skipUnless(DOCKER, "requires the hosted Docker harness")
class DockerIsolationTests(unittest.TestCase):
    def setUp(self):
        self.env = vw_hosted.instance_env()
        self.server = vw_docker.Server(self.env)
        self.addCleanup(self.server.down)

    def run_command(self, command, env, expected):
        result = subprocess.run(
            command, env=env, capture_output=True, text=True, timeout=180, cwd=REPO_ROOT
        )
        self.assertEqual(result.returncode, expected)

    def test_internal_icon_hit_and_fallback_with_downloads_disabled(self):
        self.run_command([SCRIPT_PATH, "up"], self.env, 0)
        cid = self.server.container_id()
        self.assertTrue(self.server.running(cid))
        icon = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        )
        seed = (
            'test "$DISABLE_ICON_DOWNLOAD" = true\n'
            "mkdir -p /data/icon_cache\n"
            "cat > /data/icon_cache/hit.invalid.png\n"
            'head -c "$1" /data/icon_cache/hit.invalid.png'
        )
        result = subprocess.run(
            ["docker", "exec", "-i", cid, "/bin/sh", "-ec", seed, "seed-icon", str(len(icon) + 1)],
            input=icon, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=10,
        )
        self.assertTrue(self.server.container_id() == cid)
        self.assertTrue(self.server.running(cid))
        self.assertTrue(result.stdout == icon)

        def get(path):
            self.assertTrue(self.server.running(cid))
            connection = http.client.HTTPConnection("127.0.0.1", self.server.port, timeout=5)
            try:
                connection.request("GET", path)
                response = connection.getresponse()
                self.assertEqual(response.status, 200)
                body = response.read(65537)
                self.assertLessEqual(len(body), 65536)
                self.assertTrue(self.server.running(cid))
                return response.headers, body
            finally:
                connection.close()

        _, config = get("/api/config")
        self.assertFalse("icons" in json.loads(config)["environment"])
        hit_headers, hit = get("/icons/hit.invalid/icon.png")
        miss_headers, miss = get("/icons/miss.invalid/icon.png")
        self.assertEqual(hit_headers.get_content_type(), "image/png")
        self.assertEqual(miss_headers.get_content_type(), "image/png")
        self.assertEqual(hit_headers["Cache-Control"], "public, immutable, max-age=2592000")
        self.assertEqual(miss_headers["Cache-Control"], "public, immutable, max-age=259200")
        self.assertTrue(hit == icon)
        self.assertEqual(
            hashlib.sha256(miss).hexdigest(),
            "01d7ddb3c3c46ca24f7d911abd32849aa19627c8be515273bdfb98100460aacb",
        )

    def test_failed_reset_cannot_adopt_or_remove_another_server(self):
        self.server.up()
        first = self.server.container_id()
        other = vw_docker.Server(vw_hosted.instance_env())
        self.addCleanup(other.down)
        other.up()
        self.assertNotEqual(self.server.url, other.url)
        self.assertNotEqual(first, other.container_id())
        other.down()
        for override in (
            {"RC_VW_PORT": self.env["RC_VW_PORT"]},
            {"RC_VW_INSTANCE": self.env["RC_VW_INSTANCE"]},
        ):
            with self.subTest(target=next(iter(override))):
                wrong = vw_hosted.instance_env()
                wrong.update(override)
                target = vw_docker.Server(wrong)
                self.addCleanup(target.down)
                self.run_command([SCRIPT_PATH, "reset"], wrong, 1)
                self.assertIsNone(target.container_id())
                self.assertEqual(first, self.server.container_id())
                self.assertTrue(self.server.alive(first))

    def test_start_failure_and_interruption_remove_created_container(self):
        docker = vw_docker.docker
        for error in (RuntimeError(), SystemExit(143), subprocess.TimeoutExpired("docker", 1)):
            def interrupt_after_create(*args, **kwargs):
                output = docker(*args, **kwargs)
                if args[0] == "run":
                    self.assertEqual(output, self.server.container_id())
                    raise error
                return output

            with self.subTest(error=type(error).__name__):
                with mock.patch.object(vw_docker, "docker", interrupt_after_create):
                    with self.assertRaises(type(error)) as caught:
                        self.server.up()
                self.assertIs(caught.exception, error)
                self.assertIsNone(self.server.container_id())

    def test_readiness_timeout_removes_container(self):
        env = dict(self.env, RC_VW_ALIVE_DEADLINE_SECONDS="0.001")
        self.run_command([SCRIPT_PATH, "reset"], env, 124)
        self.assertIsNone(self.server.container_id())

    def test_existing_profile_is_never_used_or_removed(self):
        scratch = vw_hosted.scratch(self.env)
        scratch.mkdir()
        self.addCleanup(shutil.rmtree, scratch)
        marker = scratch / "previous"
        marker.touch()
        self.run_command(["./scripts/test-e2e.sh", "--interop"], self.env, 1)
        self.assertEqual(list(scratch.iterdir()), [marker])
        self.assertIsNone(self.server.container_id())

    def check_interop_cleanup(self, body, deadline, expected):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            env = dict(self.env, PATH=f"{tmp}:{self.env['PATH']}")
            env["RC_INTEROP_E2E_DEADLINE_SECONDS"] = deadline
            for name, script in (
                ("npm", "exit 0"),
                ("cargo", 'mkdir "$RC_INTEROP_SCRATCH/profile"\n' + body),
            ):
                stub = root / name
                stub.write_text(f"#!/bin/sh\n{script}\n")
                stub.chmod(0o700)
            self.run_command(["./scripts/test-e2e.sh", "--interop"], env, expected)
            self.assertIsNone(self.server.container_id())
            self.assertFalse(vw_hosted.scratch(env).exists())
            with socket.socket() as check:
                check.settimeout(2)
                address = ("127.0.0.1", int(env["RC_INTEROP_PROXY_PORT"]))
                self.assertNotEqual(check.connect_ex(address), 0)

    def test_interop_failure_preserves_exit_and_removes_proxy_profile_and_server(self):
        self.check_interop_cleanup("exit 23", "30", 23)

    def test_interop_timeout_preserves_exit_and_removes_proxy_profile_and_server(self):
        self.check_interop_cleanup("exec sleep 30", "1", 124)


class ExtensionFixtureTests(unittest.TestCase):
    def run_fixture(self, *args, backend="docker", failure=""):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "scripts"
            scripts.mkdir()
            for name in ("test-e2e.sh", "deadline"):
                shutil.copy(REPO_ROOT / "scripts" / name, scripts)
            harness = """
echo "$1" >> actions
if [ "$1" = down ]; then
    if [ -n "$FAILURE" ]; then exit 29; fi
    exit 0
fi
if [ -f started ]; then
    if [ "$FAILURE" = reset ]; then exit 25; fi
    echo '{"url":"second"}'
else
    touch started
    echo '{"url":"first"}'
fi
"""
            build = """
echo "build $RC_VW_URL" >> actions
if [ "$FAILURE" = build ]; then exit 26; fi
"""
            node = """
echo "live $RC_VW_URL $*" >> actions
if [ "$FAILURE" = live ]; then exit 27; fi
if [ "$FAILURE" = timeout ]; then exec sleep 5; fi
"""
            for name, body in (
                ("vw-test.sh", harness),
                ("build-extension-wasm.sh", build),
                ("cargo", 'echo "$5 $RC_VW_URL" >> actions'),
                ("node", node),
            ):
                stub = scripts / name
                stub.write_text(f"#!/bin/sh\nset -eu\n{body}\n")
                stub.chmod(0o700)
            job = "a" * 32
            job_dir = root / ".local-test" / job
            job_dir.mkdir(parents=True)
            env = {
                "PATH": f"{scripts}:{os.environ['PATH']}",
                "RC_VW_BACKEND": backend,
                "RC_VW_JOB": job,
                "RC_VW_INSTANCE": "b" * 32,
                "RC_EXTENSION_E2E_DEADLINE_SECONDS": "1" if failure == "timeout" else "30",
                "FAILURE": failure,
            }
            result = subprocess.run(
                [scripts / "test-e2e.sh", *args], cwd=root, env=env,
                capture_output=True, text=True, timeout=20,
            )
            self.assertEqual(list(job_dir.iterdir()), [])
            actions = (root / "actions").read_text().splitlines()
            self.assertEqual(actions.count("down"), 1)
            self.assertEqual(actions[-1], "down")
            return result, actions

    def test_only_combined_docker_resets_before_extension(self):
        tap = " --test-reporter=tap"
        case = "extension/tests/e2e/vaultwarden_wasm_e2e.ts"
        for backend, args, before_build, fixture, reporter in (
            ("docker", ("--core", "--extension"), ["reset", "vaultwarden_e2e first", "reset"], "second", tap),
            ("docker", ("--extension",), ["reset"], "first", tap),
            ("apple", ("--core", "--extension"), ["reset", "vaultwarden_e2e first"], "first", ""),
        ):
            with self.subTest(backend=backend, args=args):
                result, actions = self.run_fixture(*args, backend=backend)
                self.assertEqual(result.returncode, 0)
                trash = ["reset", "trash_e2e second"] if "--core" in args else []
                self.assertEqual(actions, [
                    *before_build, f"build {fixture}", f"live {fixture} --test{reporter} {case}", *trash, "down",
                ])
                if fixture == "second":
                    self.assertEqual(result.stdout.splitlines(), [
                        "WASM stage: reset", "WASM stage: build", "WASM stage: live", "WASM stage: complete",
                    ])
                else:
                    self.assertEqual(result.stdout, "")

    def test_combined_failures_preserve_exit_stage_and_cleanup(self):
        for failure, status, stage in (
            ("reset", 25, "reset"),
            ("build", 26, "build"),
            ("live", 27, "live"),
            ("timeout", 124, "live"),
            ("down", 29, "complete"),
        ):
            with self.subTest(failure=failure):
                result, _ = self.run_fixture("--core", "--extension", failure=failure)
                self.assertEqual(result.returncode, status)
                messages = []
                output = result.stdout + "private-result\n"
                self.assertFalse(vw_hosted.complete("e2e", output, messages.append))
                self.assertIn(f"WASM stage: {stage}", messages)
                self.assertNotIn("private-", "\n".join(messages))


class LiveEvidenceTests(unittest.TestCase):
    def test_icon_failure_location_is_limited_to_the_named_test(self):
        name = "test_internal_icon_hit_and_fallback_with_downloads_disabled"
        line = Path(__file__).read_text().splitlines().index(f"    def {name}(self):") + 2
        result = f"{name} (test_vw_harness.DockerIsolationTests.{name}) ... ERROR\n"
        frame = f'  File "/private-path/test_vw_harness.py", line {line}, in {name}\n'
        expected = f"Icon fixture failed at line {line}"
        for detail, locations in (
            (frame, [expected]),
            (frame + frame, []),
            (frame.replace(name, "unrelated"), []),
            (frame.replace(str(line), "1"), []),
            (frame.replace(str(line), "99999"), []),
            (frame.replace("test_vw_harness.py", "other.py"), []),
        ):
            messages = []
            output = result + detail + "private-result\n"
            self.assertFalse(vw_hosted.complete("harness", output, messages.append))
            self.assertEqual([m for m in messages if m.startswith("Icon fixture")], locations)
            self.assertNotIn("private-", "\n".join(messages))

    def test_live_evidence_requires_each_case_and_excludes_raw_details(self):
        lines = [f"test {case} ... ok" for case in vw_hosted.CORE]
        lines.extend([
            "test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;",
            "WASM stage: reset",
            "WASM stage: build",
            "WASM stage: live",
            f"ok 1 - {vw_hosted.WASM}",
            "# tests 1\n# pass 1\n# fail 0\n# cancelled 0\n# skipped 0\n# todo 0",
            "WASM stage: complete",
        ])
        lines.extend(f"test {case} ... ok" for case in vw_hosted.TRASH)
        lines.append("test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;")
        for case in vw_hosted.INTEROP:
            lines.append(f"test {case} ... [interop pbkdf2] PASS synthetic-canary\nok")
        lines.extend([
            "test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out;",
            "Verified three isolated CLI profiles",
        ])
        output = "\n".join(lines)
        messages = []
        self.assertTrue(vw_hosted.complete("e2e", output, messages.append))
        self.assertNotIn("synthetic-canary", "\n".join(messages))
        self.assertIn("vaultwarden_e2e.folder_changes_preserve_items_on_independent_readback executed", messages)
        self.assertIn(
            "trash_e2e.checked_trash_reconciles_two_clients_on_each_side_of_the_final_read executed",
            messages,
        )
        self.assertFalse(vw_hosted.complete("e2e", output.replace("1 passed", "0 passed", 1)))
        self.assertFalse(vw_hosted.complete("e2e", output.replace("3 passed", "2 passed", 1)))
        for field in (*vw_hosted.CORE, *vw_hosted.TRASH, *vw_hosted.INTEROP, vw_hosted.WASM, lines[-1]):
            self.assertFalse(vw_hosted.complete("e2e", output.replace(field, "")))
        for before, after in (
            ("WASM stage: reset", ""),
            ("WASM stage: complete", ""),
            ("WASM stage: build", "WASM stage: build\nWASM stage: build"),
            ("WASM stage: live", "WASM stage: private-marker"),
            ("WASM stage: live", ""),
            ("WASM stage: build\nWASM stage: live", "WASM stage: live\nWASM stage: build"),
            ("# todo 0\nWASM stage: complete", "WASM stage: complete\n# todo 0"),
            ("ok 1 -", f"ok 1 - {vw_hosted.WASM}\nok 1 -"),
            ("ok 1 -", f"not ok 1 - {vw_hosted.WASM}\nok 1 -"),
            ("# skipped 0", "# skipped 1"),
            ("0 ignored", "1 ignored"),
            ("PASS synthetic-canary", "SKIP synthetic-canary"),
        ):
            messages = []
            self.assertFalse(vw_hosted.complete("e2e", output.replace(before, after), messages.append))
            self.assertNotIn("private-", "\n".join(messages))

    def test_missing_skipped_and_failed_suites_are_incomplete(self):
        for output in (
            "",
            "Ran 0 tests in 0.01s\n\nOK",
            "Ran 1 test in 0.01s\n\nOK (skipped=1)",
            "test result: ok. 0 passed; 0 failed; 2 ignored; 0 measured; 0 filtered out;",
            "test result: FAILED. 1 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out;",
            "# tests 1\n# pass 0\n# skipped 1",
        ):
            with self.subTest(output=output):
                self.assertFalse(vw_hosted.complete("harness", output))
                self.assertFalse(vw_hosted.complete("e2e", output))


if __name__ == "__main__":
    unittest.main()
