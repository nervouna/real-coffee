import contextlib
import fcntl
import hashlib
import http.client
import io
import os
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import apple_live as live
import ios_website_icons
import website_icons as icons


class AdmissionProbe:
    def __init__(self, server):
        self.lock = server.admission
        self.failed = server.failed
        self.waiting = threading.Event()
        self.releases = []

    def __enter__(self):
        if not self.lock.acquire(blocking=False):
            self.waiting.set()
            if not self.lock.acquire(timeout=30):
                raise TimeoutError

    def __exit__(self, *args):
        self.releases.append(self.failed.is_set())
        self.lock.release()


def replacement_listener():
    with socket.socket(fileno=int(sys.argv[1])) as listener:
        listener.settimeout(5)
        connection, _ = listener.accept()
        with connection:
            connection.settimeout(2)
            if connection.recv(1) != b"":
                return 1
        os.write(1, b"E")
        if not select.select([0], [], [], 10)[0] or os.read(0, 1) != b"Q":
            return 1
        listener.setblocking(False)
        try:
            connection, _ = listener.accept()
        except BlockingIOError:
            return 0
        connection.close()
        return 1


class AppleLiveTests(unittest.TestCase):
    def setUp(self):
        self.binary = live.hosted_binary()
        temp = tempfile.TemporaryDirectory(dir=self.binary.parent)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_collision_never_contacts_the_listener(self):
        with socket.socket() as other:
            other.bind((live.HOST, 0))
            other.listen()
            other.setblocking(False)
            with self.assertRaises(OSError), mock.patch("apple_live.subprocess.Popen") as launch:
                with live.instance(self.binary, self.root, other.getsockname()[1]):
                    self.fail("Accepted occupied endpoint")
            launch.assert_not_called()
            with self.assertRaises(BlockingIOError):
                other.accept()
        self.assertEqual(list(self.root.iterdir()), [])

    def test_startup_failure_removes_private_state(self):
        with self.assertRaises(live.IsolationError):
            with live.instance(Path(sys.executable), self.root):
                self.fail("Accepted an exited server")
        self.assertEqual(list(self.root.iterdir()), [])

    def test_icon_gateway_reserves_before_launch_and_reaps_before_storage_cleanup(self):
        child = mock.Mock()
        child.poll.return_value = None
        child.wait.return_value = 0

        def terminating():
            self.assertEqual(server.fileno(), -1)
            self.assertTrue(server.data.is_dir())

        child.terminate.side_effect = terminating
        with (
            mock.patch("apple_live.subprocess.Popen", return_value=child) as launch,
            mock.patch("apple_live.listener", return_value=(live.HOST, 12346)),
            mock.patch("apple_live.verified_stream", return_value=contextlib.nullcontext(mock.Mock())),
            mock.patch("apple_live.health") as health,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            with icons.icon_server(self.binary, self.root) as server:
                self.assertTrue(server.data.is_dir())
                self.assertGreaterEqual(server.fileno(), 3)
                launch.assert_not_called()
                with server.admit():
                    launch.assert_called_once()
                    child.terminate.assert_not_called()
                child.terminate.assert_not_called()
            health.assert_not_called()
        child.terminate.assert_called_once()
        child.wait.assert_called_once_with(timeout=15)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_interference_preserves_the_other_instance(self):
        with live.instance(self.binary, self.root) as first:
            marker = first.data / "marker"
            marker.touch()
            with self.assertRaises(live.IsolationError):
                with live.instance(self.binary, self.root) as second:
                    self.assertNotEqual(first.endpoint, second.endpoint)
                    self.assertNotEqual(first.data, second.data)
                    second.endpoint = first.endpoint
                    with self.assertRaises((OSError, http.client.HTTPException)):
                        live.health(second)
                    self.assertTrue(second.failed.is_set())
            self.assertFalse(second.data.exists())
            self.assertIsNotNone(second.child.returncode)
            self.assertTrue(marker.is_file())
            live.health(first)
        self.assertFalse(first.data.exists())
        self.assertEqual(list(self.root.iterdir()), [])

    def test_replaced_process_is_not_contacted_or_stopped(self):
        with socket.socket() as other:
            other.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            with self.assertRaises(live.IsolationError):
                with live.instance(self.binary, self.root) as server:
                    server.child.terminate()
                    server.child.wait(timeout=20)
                    other.bind(server.endpoint)
                    other.listen()
                    other.setblocking(False)
                    with self.assertRaises((OSError, http.client.HTTPException)):
                        live.health(server)
            with self.assertRaises(BlockingIOError):
                other.accept()
            self.assertEqual(live.listening_address(other), server.endpoint)
            with self.assertRaises(BlockingIOError):
                other.accept()
        self.assertEqual(list(self.root.iterdir()), [])

    @contextlib.contextmanager
    def replacement(self, endpoint):
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(endpoint)
            listener.listen()
            fd = listener.fileno()
            code = "from test_apple_live import replacement_listener; raise SystemExit(replacement_listener())"
            child = subprocess.Popen(
                [sys.executable, "-S", "-c", code, str(fd)], pass_fds=(fd,),
                cwd=Path(__file__).resolve().parent, env={"HOME": str(self.root), "TMPDIR": str(self.root)},
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0,
            )
        with child:
            yield child
            self.assertIsNone(child.poll())
            child.stdin.write(b"Q")
            self.assertEqual(child.wait(timeout=3), 0)

    def test_listener_replaced_after_check_closes_one_empty_stream_and_blocks_waiters(self):
        checked = threading.Event()
        release = threading.Event()
        verified = threading.Event()
        connect = live.connect_backend

        def pause_before_connect(port):
            checked.set()
            if not release.wait(30):
                raise TimeoutError
            return connect(port)

        def queue_client(server):
            accepted, client = socket.socketpair()
            self.addCleanup(accepted.close)
            self.addCleanup(client.close)
            client.settimeout(3)
            client.sendall(b"pending")
            server.process_request(accepted, None)
            return client

        def run_client(server, root):
            probe = AdmissionProbe(server)
            with (
                mock.patch.object(server, "admission", probe),
                mock.patch("apple_live.listener", wraps=live.listener) as lookup,
                mock.patch("apple_live.connect_backend", side_effect=pause_before_connect) as dial,
                mock.patch("apple_live.verify_connection", wraps=live.verify_connection) as verify,
                mock.patch("apple_live.verify_local_connection", wraps=live.verify_local_connection) as local,
                mock.patch.object(live.Relay, "forward", autospec=True, side_effect=live.Relay.forward) as forward,
            ):
                try:
                    first = queue_client(server)
                    self.assertTrue(checked.wait(8))
                    lookup.assert_called_once_with(server.child, 0)
                    second = queue_client(server)
                    self.assertTrue(probe.waiting.wait(3))
                    server.child.terminate()
                    server.child.wait(timeout=20)
                    other = fixtures.enter_context(self.replacement(server.endpoint))
                finally:
                    release.set()
                self.assertTrue(server.failed.wait(3))
                self.assertTrue(select.select([other.stdout], [], [], 5)[0])
                self.assertEqual(other.stdout.read(1), b"E")
                for client in (first, second, queue_client(server)):
                    try:
                        self.assertEqual(client.recv(1), b"")
                    except ConnectionResetError:
                        pass
                self.assertIsNone(other.poll())
                self.assertGreaterEqual(len(probe.releases), 2)
                self.assertTrue(all(probe.releases))
                lookup.assert_called_once_with(server.child, 0)
                dial.assert_called_once_with(server.endpoint[1])
                verify.assert_called_once()
                local.assert_not_called()
                forward.assert_not_called()
                verified.set()
            return 0, passing_output()

        messages = []
        with contextlib.ExitStack() as fixtures:
            with (
                mock.patch("apple_live.run_client", run_client),
                mock.patch("apple_live.health", wraps=live.health) as health,
                mock.patch("apple_live.complete", wraps=live.complete) as complete,
            ):
                self.assertEqual(live.exercise(self.binary, self.root, messages.append), 1)
                self.assertTrue(verified.is_set())
                health.assert_called_once()
                complete.assert_not_called()
        self.assertEqual(list(self.root.iterdir()), [])
        self.assertFalse(any("passed" in message for message in messages))

    def test_admission_failure_stops_the_active_client(self):
        failed = threading.Event()
        queues = []
        create = select.kqueue

        def watch():
            queue = create()
            queues.append(queue)
            return queue

        with subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"], cwd=self.root,
            env=live.client_environment(self.root), start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        ) as process:
            failed.set()
            start = time.monotonic()
            with mock.patch("apple_live.select.kqueue", watch):
                self.assertEqual(live.wait_client(process, failed), 1)
            self.assertLess(time.monotonic() - start, 8)
            self.assertEqual(len(queues), 1)
            self.assertTrue(queues[0].closed)
            self.assertIsNotNone(process.returncode)

    def test_peer_mismatch_transmits_no_bytes(self):
        with live.instance(self.binary, self.root) as server, socket.socket() as other:
            other.bind((live.HOST, 0))
            other.listen()
            with socket.create_connection(other.getsockname(), timeout=3) as stream:
                peer, _ = other.accept()
                with peer:
                    peer.settimeout(3)
                    with mock.patch("apple_live.connect_backend", return_value=stream):
                        with self.assertRaises(live.IsolationError):
                            with live.verified_stream(server) as upstream:
                                upstream.sendall(b"must not pass")
                    self.assertEqual(peer.recv(1), b"")
            live.health(server)

    def test_accepted_port_without_owned_connection_fails_closed(self):
        with live.instance(self.binary, self.root) as server:
            prefix = f"{live.HOST}:{server.endpoint[1]}->{live.HOST}:"
            expected = prefix + "12345"
            other = prefix + "12346"
            for names in ([], [expected, expected], [other]):
                with (
                    mock.patch("apple_live.sockets", side_effect=[names]) as lookup,
                    mock.patch("apple_live.time", wraps=time) as clock,
                ):
                    with self.assertRaises(live.IsolationError):
                        live.verify_child_connection(server, (live.HOST, 12345))
                    lookup.assert_called_once_with(server.child, "ESTABLISHED")
                    clock.sleep.assert_not_called()
            with mock.patch("apple_live.sockets", return_value=[other, expected]):
                live.verify_child_connection(server, (live.HOST, 12345))
            live.health(server)

    def test_missing_proof_closes_the_stream_before_releasing_admission(self):
        streams = []
        connect = live.connect_backend
        sockets = live.sockets

        @contextlib.contextmanager
        def observe(port):
            try:
                with connect(port) as stream:
                    streams.append(stream)
                    yield stream
            finally:
                self.assertTrue(probe.lock.locked())
                self.assertEqual([stream.fileno() for stream in streams], [-1])

        def lookup(child, state):
            if state == "LISTEN":
                return sockets(child, state)
            self.assertIsNone(child.poll())
            return []

        with self.assertRaises(live.IsolationError):
            with live.instance(self.binary, self.root) as server:
                probe = AdmissionProbe(server)
                with (
                    mock.patch.object(server, "admission", probe),
                    mock.patch("apple_live.connect_backend", observe),
                    mock.patch("apple_live.sockets", side_effect=lookup) as inspect,
                    mock.patch("apple_live.time", wraps=time) as clock,
                ):
                    clock.sleep.side_effect = AssertionError("Unexpected polling during admission")
                    with self.assertRaises(live.IsolationError), server.admit():
                        self.fail("Admitted an unverified stream")
                    self.assertEqual(inspect.call_args_list, [
                        mock.call(server.child, "LISTEN"), mock.call(server.child, "ESTABLISHED"),
                    ])
                    clock.sleep.assert_not_called()
                    self.assertIsNone(server.child.poll())
        self.assertEqual(len(streams), 1)
        self.assertEqual(probe.releases, [True])
        self.assertEqual(list(self.root.iterdir()), [])

    @contextlib.contextmanager
    def unused_url(self):
        with socket.socket() as sentinel:
            sentinel.bind((live.HOST, 0))
            sentinel.listen()
            sentinel.setblocking(False)
            yield f"http://{live.HOST}:{sentinel.getsockname()[1]}"
            with self.assertRaises(BlockingIOError):
                sentinel.accept()

    def test_client_uses_the_inherited_listening_socket_only(self):
        with socket.socket() as listener, self.unused_url() as url:
            listener.bind((live.HOST, 0))
            fd = listener.fileno()
            env = live.client_environment(self.root)
            env.update(RC_APPLE_LIVE_FD=str(fd), RC_VW_URL=url)

            def check():
                return subprocess.run(
                    [sys.executable, "scripts/apple_live.py", "endpoint"],
                    env=env, pass_fds=(fd,), capture_output=True, text=True, timeout=10,
                )

            self.assertNotEqual(check().returncode, 0)
            listener.listen()
            valid = check()
            self.assertEqual(valid.returncode, 0)
            self.assertEqual(valid.stdout.strip(), f"http://{live.HOST}:{listener.getsockname()[1]}")
            listener.setblocking(False)
            with self.assertRaises(BlockingIOError):
                listener.accept()

    def test_another_listening_descriptor_cannot_validate_the_chosen_fd(self):
        with (
            socket.socket() as listener,
            socket.socket() as bound,
            socket.socket(type=socket.SOCK_DGRAM) as datagram,
            socket.socket(socket.AF_UNIX) as local,
            tempfile.TemporaryFile(dir=self.root) as regular,
        ):
            for sock in (listener, bound, datagram):
                sock.bind((live.HOST, 0))
            listener.listen()
            listener.setblocking(False)
            env = live.client_environment(self.root)
            env["RC_VW_URL"] = f"http://{live.HOST}:{listener.getsockname()[1]}"
            for name, source in (
                ("bound", bound), ("datagram", datagram), ("unix", local), ("file", regular),
            ):
                with self.subTest(source=name):
                    env["RC_APPLE_LIVE_FD"] = str(source.fileno())
                    result = subprocess.run(
                        [sys.executable, "scripts/apple_live.py", "endpoint"],
                        env=env, pass_fds=(listener.fileno(), source.fileno()),
                        capture_output=True, timeout=10,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(len(result.stdout), 0)
                    self.assertFalse(b"127.0.0.1" in result.stderr)
            with self.assertRaises(BlockingIOError):
                listener.accept()

    def test_listener_proof_requires_one_exact_pid_fd_family_protocol_address_and_state(self):
        with socket.socket() as listener:
            listener.bind((live.HOST, 0))
            listener.listen()
            pid = os.getpid()
            fd = listener.fileno()
            host, port = listener.getsockname()
            record = f"p{pid}\nf{fd}\ntIPv4\nPTCP\nn{host}:{port}\nTST=LISTEN\n"
            result = subprocess.CompletedProcess([], 0, record, "")
            with mock.patch("apple_live.subprocess.run", return_value=result) as inspect:
                self.assertEqual(live.listening_address(listener), (host, port))
                args = inspect.call_args.args[0]
                self.assertIn("-a", args)
                self.assertEqual(args[args.index("-p") + 1], str(pid))
                self.assertEqual(args[args.index("-d") + 1], str(fd))
                self.assertIn("-i4TCP", args)
                self.assertIn("-sTCP:LISTEN", args)
                for invalid in (
                    "", record + record, record + f"f{fd}\n",
                    record.replace(f"p{pid}", f"p{pid + 1}"),
                    record.replace(f"f{fd}", f"f{fd + 1}"),
                    record.replace("tIPv4", "tIPv6"),
                    record.replace("PTCP", "PUDP"),
                    record.replace(host, "127.0.0.2"),
                    record.replace(f":{port}", ":0"),
                    record.replace("TST=LISTEN", "TST=BOUND"),
                    record.replace("TST=LISTEN\n", ""),
                ):
                    result.stdout = invalid
                    with self.assertRaises(live.IsolationError):
                        live.listening_address(listener)
                result.stdout = record
                result.returncode = 1
                with self.assertRaises(live.IsolationError):
                    live.listening_address(listener)

    def test_missing_live_configuration_fails_without_a_server(self):
        env = live.client_environment(self.root)
        with self.unused_url() as url:
            env["RC_VW_URL"] = url
            result = subprocess.run(
                ["./scripts/test-e2e.sh", "--apple"],
                env=env, capture_output=True, timeout=10,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(b"127.0.0.1" in result.stdout + result.stderr)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_client_environment_ignores_inherited_credentials_and_proxies(self):
        names = ["HTTP_PROXY", "https_proxy", "ALL_PROXY", "GITHUB_TOKEN", "RC_VW_URL",
                 "RC_APPLE_E2E_PASSWORD", "RC_APPLE_E2E_EMAIL", "RC_APPLE_E2E_WRITE_EMAIL"]
        with mock.patch.dict(os.environ, dict.fromkeys(names, "unused")):
            client = live.client_environment(self.root)
            server = live.server_environment(self.root, 12345)
        for name in names:
            self.assertNotIn(name, client)
            self.assertNotIn(name, server)
        self.assertEqual(server["ROCKET_ADDRESS"], live.HOST)
        self.assertEqual(server["ROCKET_PORT"], "0")
        self.assertEqual(server["DATA_FOLDER"], str(self.root))
        self.assertEqual(server["DISABLE_ICON_DOWNLOAD"], "true")

    def test_early_shell_exit_does_not_leave_a_writer_after_cancellation(self):
        self.check_writer_cleanup(cancel=True)

    def test_stage_timeout_drains_the_supervised_group_including_grandchildren(self):
        self.check_writer_cleanup(cancel=False)

    def check_writer_cleanup(self, *, cancel):
        writer = self.root / "writer.py"
        writer.write_text(
            "import fcntl, os, signal\n"
            "from pathlib import Path\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "if os.environ.get('RC_VW_URL') == os.environ['EXPECTED_APPLE_ENDPOINT']:\n"
            "    Path('endpoint-verified').touch()\n"
            "with open('ready', 'w') as ready:\n"
            "    fcntl.flock(ready, fcntl.LOCK_EX)\n"
            "    print(os.getpgrp(), file=ready, flush=True)\n"
            "    with open('release') as gate:\n"
            "        fcntl.flock(gate, fcntl.LOCK_SH)\n"
            "    Path('late').touch()\n"
        )
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ("test-e2e.sh", "apple_live.py", "hosted.py", "deadline"):
            shutil.copy2(Path(live.__file__).with_name(name), scripts / name)
        build = scripts / "build-apple-rust.sh"
        if cancel:
            build.write_text("#!/bin/bash\nexec python3 writer.py\n")
            shell = "trap 'exit 23' TERM; ./scripts/test-e2e.sh --apple & wait"
            command = ["/bin/bash", "-c", shell]
        else:
            build.write_text("#!/bin/bash\npython3 writer.py &\nwait \"$!\"\n")
            command = ["./scripts/test-e2e.sh", "--apple"]
        build.chmod(0o700)
        ready = self.root / "ready"
        with (self.root / "release").open("w") as gate, socket.socket() as listener:
            fcntl.flock(gate, fcntl.LOCK_EX)
            listener.bind((live.HOST, 0))
            listener.listen()
            env = live.client_environment(self.root)
            env["RC_APPLE_LIVE_FD"] = str(listener.fileno())
            env["EXPECTED_APPLE_ENDPOINT"] = f"http://{live.HOST}:{listener.getsockname()[1]}"
            if not cancel:
                env["RC_APPLE_BUILD_DEADLINE_SECONDS"] = "3"
            process = subprocess.Popen(
                command, cwd=self.root, env=env, pass_fds=(listener.fileno(),),
                start_new_session=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            try:
                deadline = time.monotonic() + 10
                while not ready.exists() or not ready.stat().st_size:
                    if time.monotonic() >= deadline:
                        self.fail("Writer never became ready")
                    time.sleep(0.01)
                self.assertEqual(int(ready.read_text()), process.pid)
                self.assertTrue((self.root / "endpoint-verified").is_file())
                with mock.patch.object(live, "cancel_signal", None):
                    if cancel:
                        live.interrupted(signal.SIGTERM, None)
                        live.interrupted(signal.SIGINT, None)
                    expired = threading.Event()
                    timer = threading.Timer(9, expired.set)
                    timer.start()
                    try:
                        start = time.monotonic()
                        status = live.wait_client(process, expired)
                        self.assertLess(time.monotonic() - start, 9)
                    finally:
                        timer.cancel()
            finally:
                if process.returncode is None:
                    live.drain_client(process)
        self.assertEqual(status, 128 + signal.SIGTERM if cancel else 124)
        self.assertEqual(process.returncode, 23 if cancel else 124)
        with ready.open() as done:
            fcntl.flock(done, fcntl.LOCK_SH)
        self.assertFalse((self.root / "late").exists())
        with self.assertRaises(ProcessLookupError):
            os.killpg(process.pid, 0)

    def test_ignored_child_exit_signals_prevent_client_launch(self):
        with mock.patch("apple_live.signal.getsignal", return_value=signal.SIG_IGN):
            with mock.patch("apple_live.subprocess.Popen") as launch:
                with self.assertRaises(live.IsolationError):
                    live.run_client(None, self.root)
                launch.assert_not_called()

    def test_native_stages_keep_timeouts_and_failure_codes(self):
        self.assertEqual(live.run_stage(["1", "--", sys.executable, "-c", "import time; time.sleep(30)"]), 124)
        self.assertEqual(live.run_stage(["10", "--", sys.executable, "-c", "raise SystemExit(37)"]), 37)

    def test_startup_timeout_precedes_child_shutdown_failure(self):
        child = mock.Mock()
        child.poll.return_value = None
        child.wait.return_value = 1
        timeout = subprocess.TimeoutExpired("listener", 5)
        with (
            mock.patch("apple_live.subprocess.Popen", return_value=child),
            mock.patch("apple_live.listener", side_effect=timeout),
        ):
            status = live.exercise(self.binary, self.root, lambda _: None)
        self.assertEqual(status, 124)
        child.terminate.assert_called_once_with()
        child.wait.assert_called_once_with(timeout=15)
        self.assertEqual(list(self.root.iterdir()), [])

    def test_idle_streams_close_before_the_owned_server_stops(self):
        self.check_held_relay(0, 0)

    def test_inflight_verification_finishes_before_child_reap(self):
        self.check_held_relay(0, 0, verifying=True)

    def test_late_handler_failure_rejects_success_and_preserves_client_failure(self):
        self.check_held_relay(0, 1, fail=True)
        self.check_held_relay(37, 37, fail=True)

    def check_held_relay(self, status, expected, *, verifying=False, fail=False):
        accepted, client = socket.socketpair()
        upstream, backend = socket.socketpair()
        for stream in (accepted, client, upstream, backend):
            self.addCleanup(stream.close)
            stream.settimeout(3)
        entered = threading.Event()
        owner = mock.Mock()
        owner.poll.return_value = None
        owner.wait.return_value = 0

        @contextlib.contextmanager
        def held(server):
            handler = threading.current_thread()

            def before_stop():
                self.assertFalse(handler.is_alive())
                self.assertEqual(server.fileno(), -1)
                self.assertEqual(accepted.fileno(), -1)
                self.assertEqual(upstream.fileno(), -1)
                self.assertTrue(server.data.is_dir())
                self.assertEqual(server.failed.is_set(), fail)

            owner.terminate.side_effect = before_stop
            with upstream:
                entered.set()
                if verifying:
                    if not server.closing.wait(3) or server.child.poll() is not None:
                        raise live.IsolationError
                yield upstream
                if fail:
                    raise OSError("private relay error")

        def run_client(server, root):
            server.process_request(accepted, None)
            self.assertTrue(entered.wait(3))
            if not verifying:
                client.sendall(b"x")
                self.assertEqual(backend.recv(1), b"x")
                self.assertFalse(server.admission.locked())
            return status, passing_output()

        messages = []
        with (
            mock.patch("apple_live.subprocess.Popen", return_value=owner),
            mock.patch("apple_live.listener", return_value=(live.HOST, 12345)),
            mock.patch("apple_live.health"),
            mock.patch("apple_live.verified_stream", held),
            mock.patch("apple_live.run_client", run_client),
        ):
            start = time.monotonic()
            result = live.exercise(self.binary, self.root, messages.append)
            self.assertLess(time.monotonic() - start, 8)
        self.assertEqual(result, expected)
        if verifying:
            self.assertEqual(owner.poll.call_count, 2)
        owner.terminate.assert_called_once_with()
        owner.wait.assert_called_once_with(timeout=15)
        self.assertEqual(client.recv(1), b"")
        self.assertEqual(backend.recv(1), b"")
        self.assertNotIn("private relay error", "\n".join(messages))
        self.assertEqual(list(self.root.iterdir()), [])

    def test_metal_mount_path_stays_blocked_through_server_shutdown(self):
        attempts = []
        original_stop = live.stop

        def attempt_mount():
            mounts = home / "Library/Developer/DVTDownloads/MetalToolchain/mounts"
            self.assertTrue(mounts.is_file())
            self.assertFalse(mounts.is_symlink())
            with self.assertRaises(NotADirectoryError):
                (mounts / ("a" * 40)).mkdir()
            attempts.append(True)

        def client(server, root):
            nonlocal home
            home = root
            env = live.client_environment(root)
            for key in ("HOME", "CFFIXED_USER_HOME", "TMPDIR"):
                self.assertEqual(env[key], str(home))
            attempt_mount()
            return status, passing_output()

        def stop(child):
            original_stop(child)
            attempt_mount()

        for status in (0, 37, 124, 143):
            home = None
            attempts.clear()
            with (
                self.subTest(status=status),
                mock.patch("apple_live.run_client", client),
                mock.patch("apple_live.stop", stop),
            ):
                self.assertEqual(live.exercise(self.binary, self.root, lambda _: None), status)
                self.assertEqual(len(attempts), 2)
                self.assertEqual(list(self.root.iterdir()), [])

    def test_replaced_metal_path_rejects_success_and_preserves_client_failure(self):
        def client(server, root):
            mounts = root / "Library/Developer/DVTDownloads/MetalToolchain/mounts"
            mounts.unlink()
            mounts.mkdir()
            marker = mounts / "unrelated"
            marker.touch()
            markers.append(marker)
            return status, passing_output()

        for status, expected in ((0, 1), (37, 37)):
            markers = []
            messages = []
            with self.subTest(status=status), mock.patch("apple_live.run_client", client):
                self.assertEqual(live.exercise(self.binary, self.root, messages.append), expected)
                self.assertTrue(markers[0].is_file())
                self.assertNotIn(str(self.root), "\n".join(messages))
                self.assertNotIn("Apple live server and disposable storage removed", messages)

    def test_swapped_workspace_never_creates_a_retirement_directory_through_a_link(self):
        other = self.root / "other"
        other.mkdir()
        workspace = self.root / "workspace"
        workspace.mkdir(mode=0o700)
        with self.assertRaises(live.IsolationError):
            with live.client_home(workspace):
                workspace.rename(self.root / "original")
                workspace.symlink_to(other, target_is_directory=True)
        self.assertEqual(list(other.iterdir()), [])

    def test_swapped_home_or_metal_ancestor_never_follows_a_link(self):
        other = self.root / "other"
        other.mkdir()
        marker = other / "marker"
        marker.touch()
        for name in (".", "Library/Developer"):
            with self.subTest(name=name), self.assertRaises(live.IsolationError):
                with live.client_home(self.root) as home:
                    target = home / name
                    target.rename(target.with_suffix(".original"))
                    target.symlink_to(other, target_is_directory=True)
            self.assertTrue(marker.is_file())
            self.assertTrue(target.is_symlink())

    def test_replacement_during_home_retirement_is_not_recursively_removed(self):
        rename = os.rename
        markers = []

        def replace(*args, **kwargs):
            mounts = home / "Library/Developer/DVTDownloads/MetalToolchain/mounts"
            mounts.unlink()
            mounts.mkdir()
            (mounts / "marker").touch()
            rename(*args, **kwargs)
            markers.extend(self.root.rglob("marker"))

        with mock.patch("apple_live.os.rename", replace), self.assertRaises(live.IsolationError):
            with live.client_home(self.root) as home:
                pass
        self.assertEqual(len(markers), 1)
        self.assertTrue(markers[0].is_file())

    def test_unrelated_mount_is_never_entered_during_home_cleanup(self):
        lstat = os.lstat

        def mounted(name, **kwargs):
            entry = lstat(name, **kwargs)
            if name == "other-volume":
                return mock.Mock(st_dev=entry.st_dev + 1)
            return entry

        with mock.patch("apple_live.os.lstat", mounted), self.assertRaises(live.IsolationError):
            with live.client_home(self.root) as home:
                other = home / "other-volume"
                other.mkdir()
                marker = other / "marker"
                marker.touch()
        self.assertEqual(len(list(self.root.rglob("marker"))), 1)

    def test_late_recreation_of_retired_home_fails_without_removing_the_replacement(self):
        rename = os.rename

        def recreate(*args, **kwargs):
            rename(*args, **kwargs)
            home.mkdir()
            (home / "late").touch()

        with mock.patch("apple_live.os.rename", recreate), self.assertRaises(live.IsolationError):
            with live.client_home(self.root) as home:
                pass
        self.assertTrue((home / "late").is_file())

    def test_cleanup_failure_cannot_turn_a_failed_child_into_success(self):
        messages = []
        with mock.patch("apple_live.stop", side_effect=self.stop_then_fail):
            with mock.patch("apple_live.run_client", return_value=(37, "untrusted output")):
                self.assertEqual(live.exercise(self.binary, self.root, messages.append), 37)
            with mock.patch("apple_live.run_client", return_value=(0, passing_output())):
                self.assertNotEqual(live.exercise(self.binary, self.root, messages.append), 0)
        self.assertNotIn("untrusted output", "\n".join(messages))
        self.assertEqual(list(self.root.iterdir()), [])

    @staticmethod
    def stop_then_fail(child):
        child.terminate()
        child.wait(timeout=20)
        raise live.IsolationError


def passing_output():
    lines = [
        "test seeds_apple_e2e_account_with_one_login ... ok",
        "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 1s",
        "◇ Test run started.",
    ]
    for group in live.SUITES:
        lines.append(f"◇ Suite {group} started.")
        for case in sorted(live.KIT_LIVE_CASES):
            suite, name = case.split("/")
            if suite == group:
                lines.append(f"◇ Test {name} started.")
                lines.append(f"✔ Test {name} passed after 1 second.")
        lines.append(f"✔ Suite {group} passed after 2 seconds.")
    lines.append("✔ Test run with 5 tests in 2 suites passed after 3 seconds.")
    return "\n".join(lines)


class GatewayDescriptorTests(unittest.TestCase):
    def setUp(self):
        with mock.patch("apple_live.socketserver.ThreadingTCPServer.__init__", return_value=None):
            self.server = live.Gateway((live.HOST, 0))
        self.server.child = mock.Mock()
        self.server.child.poll.return_value = None
        self.server.endpoint = (live.HOST, 12345)
        self.stream = mock.Mock(spec=socket.socket)
        self.stream.family = socket.AF_INET
        self.stream.type = socket.SOCK_STREAM
        self.stream.fileno.return_value = 83
        self.stream.getsockname.return_value = (live.HOST, 12346)
        self.stream.getpeername.return_value = self.server.endpoint
        self.local = f"{live.HOST}:12346->{live.HOST}:12345"
        self.remote = f"{live.HOST}:12345->{live.HOST}:12346"
        self.record = f"p{os.getpid()}\nf83\ntIPv4\nPTCP\nn{self.local}\nTST=ESTABLISHED\n"

    def test_both_exact_legs_are_required_in_order_before_admission(self):
        def established(child, state):
            inspect.assert_called_once_with(
                ["/usr/sbin/lsof", "-nP", "-a", "-p", str(os.getpid()), "-d", "83",
                 "-i4TCP", "-sTCP:ESTABLISHED", "-FpftPnT", "-Ts"],
                capture_output=True, text=True, timeout=5,
            )
            return [self.remote]

        result = subprocess.CompletedProcess([], 0, self.record, "")
        with (
            mock.patch("apple_live.listener", return_value=self.server.endpoint) as listener,
            mock.patch("apple_live.connect_backend", return_value=contextlib.closing(self.stream)) as dial,
            mock.patch("apple_live.subprocess.run", return_value=result) as inspect,
            mock.patch("apple_live.sockets", side_effect=established) as child_proof,
            self.server.admit() as stream,
        ):
            self.assertIs(stream, self.stream)
            listener.assert_called_once_with(self.server.child, 0)
            dial.assert_called_once_with(self.server.endpoint[1])
            child_proof.assert_called_once_with(self.server.child, "ESTABLISHED")
            stream.sendall.assert_not_called()
        self.stream.close.assert_called_once()
        self.assertFalse(self.server.failed.is_set())

    def test_incomplete_ambiguous_or_reversed_local_descriptors_are_rejected(self):
        pid = os.getpid()
        for index, record in enumerate((
            "", self.record * 2, self.record + "f84\n", self.record + f"p{pid}\n",
            self.record.replace(f"p{pid}", f"p{pid + 1}"),
            self.record.replace("f83", "f84"),
            self.record.replace("tIPv4", "tIPv6"),
            self.record.replace("PTCP", "PUDP"),
            self.record.replace(self.local, self.remote),
            self.record.replace("12345", "12347"),
            self.record.replace("12346", "12347"),
            self.record.replace(live.HOST, "127.0.0.2"),
            self.record.replace("ESTABLISHED", "LISTEN"),
            self.record.replace("TST=ESTABLISHED\n", ""),
            self.record + f"n{self.local}\n",
        )):
            result = subprocess.CompletedProcess([], 0, record, "")
            with self.subTest(index=index), mock.patch("apple_live.subprocess.run", return_value=result) as inspect:
                with self.assertRaises(live.IsolationError):
                    live.verify_local_connection(self.stream, self.server.endpoint)
                inspect.assert_called_once()

    def test_changed_descriptor_invalidates_an_otherwise_exact_snapshot(self):
        self.stream.fileno.side_effect = [83, 84]
        result = subprocess.CompletedProcess([], 0, self.record, "")
        with (
            mock.patch("apple_live.subprocess.run", return_value=result) as inspect,
            mock.patch("apple_live.sockets") as child_proof,
            self.assertRaises(live.IsolationError),
        ):
            live.verify_connection(self.server, self.stream)
        inspect.assert_called_once()
        child_proof.assert_not_called()
        self.stream.sendall.assert_not_called()

    def test_wrong_socket_kind_and_unowned_descriptors_never_trigger_inspection(self):
        for family, kind, fd in (
            (socket.AF_INET6, socket.SOCK_STREAM, 83),
            (socket.AF_INET, socket.SOCK_DGRAM, 83),
            (socket.AF_INET, socket.SOCK_STREAM, 2),
            (socket.AF_INET, socket.SOCK_STREAM, -1),
        ):
            self.stream.family = family
            self.stream.type = kind
            self.stream.fileno.return_value = fd
            with mock.patch("apple_live.subprocess.run") as inspect:
                with self.assertRaises(live.IsolationError):
                    live.verify_local_connection(self.stream, self.server.endpoint)
                inspect.assert_not_called()

    def test_unavailable_local_proof_closes_before_unlock_without_child_lookup_or_forwarding(self):
        probe = AdmissionProbe(self.server)
        failure = subprocess.CompletedProcess([], 1, self.record, "private")
        with (
            mock.patch.object(self.server, "admission", probe),
            mock.patch("apple_live.listener", return_value=self.server.endpoint),
            mock.patch("apple_live.connect_backend", return_value=contextlib.closing(self.stream)) as dial,
            mock.patch("apple_live.subprocess.run", return_value=failure) as inspect,
            mock.patch("apple_live.sockets") as child_proof,
            mock.patch.object(live.Relay, "forward") as forward,
            self.assertRaises(live.IsolationError),
        ):
            self.stream.close.side_effect = lambda: self.assertTrue(probe.lock.locked())
            live.Relay(mock.Mock(), None, self.server)
        dial.assert_called_once_with(self.server.endpoint[1])
        inspect.assert_called_once()
        self.stream.close.assert_called_once()
        self.stream.sendall.assert_not_called()
        forward.assert_not_called()
        child_proof.assert_not_called()
        self.assertEqual(probe.releases, [True])
        self.assertEqual(self.server.failure_phase, "gateway-descriptor")

    def test_child_exit_during_local_proof_stops_before_any_child_inspection(self):
        self.server.child.poll.side_effect = [None, 0]
        result = subprocess.CompletedProcess([], 0, self.record, "")
        with mock.patch("apple_live.subprocess.run", return_value=result) as inspect:
            with self.assertRaises(live.IsolationError):
                live.verify_connection(self.server, self.stream)
            inspect.assert_called_once()
        self.stream.sendall.assert_not_called()


class OnDemandGatewayTests(unittest.TestCase):
    def setUp(self):
        with mock.patch("apple_live.socketserver.ThreadingTCPServer.__init__", return_value=None):
            self.server = live.Gateway((live.HOST, 0))
        self.server.server_address = (live.HOST, 12345)
        self.server.data = Path("private")
        self.server.on_demand_binary = Path("private") / "vaultwarden"

    def test_first_admission_launches_once_and_each_stream_requires_ownership(self):
        endpoint = (live.HOST, 12346)

        @contextlib.contextmanager
        def verified(server):
            self.assertTrue(server.admission.locked())
            self.assertIs(server.child, launch.return_value)
            self.assertEqual(server.endpoint, endpoint)
            yield mock.Mock()

        with (
            mock.patch("apple_live.subprocess.Popen") as launch,
            mock.patch("apple_live.listener", return_value=endpoint) as listen,
            mock.patch("apple_live.verified_stream", side_effect=verified) as verify,
            mock.patch("apple_live.health") as health,
        ):
            launch.assert_not_called()
            self.assertFalse(self.server.admitted.is_set())
            with self.server.admit(), self.server.admit():
                self.assertTrue(self.server.admitted.is_set())
            launch.assert_called_once_with(
                [self.server.on_demand_binary], cwd=self.server.data,
                env=live.server_environment(self.server.data, self.server.server_address[1]),
                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            )
            listen.assert_called_once_with(launch.return_value, 60)
            self.assertEqual(verify.call_args_list, [mock.call(self.server), mock.call(self.server)])
            health.assert_not_called()

    def test_failed_launch_is_terminal(self):
        with (
            mock.patch("apple_live.subprocess.Popen", side_effect=OSError("private")) as launch,
            mock.patch("apple_live.verified_stream") as verify,
        ):
            with self.assertRaises(OSError), self.server.admit():
                self.fail("Admitted a failed launch")
            with self.assertRaises(live.RelayClosed), self.server.admit():
                self.fail("Reopened a failed launch")
            launch.assert_called_once()
            verify.assert_not_called()
        self.assertEqual(self.server.failure_phase, "backend-launch")
        self.assertTrue(self.server.failed.is_set())

    def test_cancellation_seals_an_unused_gateway_without_launching(self):
        with mock.patch("apple_live.subprocess.Popen") as launch:
            with mock.patch.object(live, "cancel_signal", signal.SIGTERM):
                with self.assertRaises(live.RelayClosed), self.server.admit():
                    self.fail("Admitted after cancellation")
            with self.assertRaises(live.RelayClosed), self.server.admit():
                self.fail("Reopened after cancellation")
            launch.assert_not_called()

    def test_cancellation_during_startup_cannot_open_a_stream(self):
        def cancel(child, timeout):
            live.interrupted(signal.SIGTERM, None)
            return live.HOST, 12346

        with (
            mock.patch.object(live, "cancel_signal", None),
            mock.patch("apple_live.subprocess.Popen") as launch,
            mock.patch("apple_live.listener", side_effect=cancel),
            mock.patch("apple_live.verified_stream") as verify,
            self.assertRaises(live.RelayClosed),
            self.server.admit(),
        ):
            self.fail("Opened a cancelled backend")
        launch.assert_called_once()
        verify.assert_not_called()
        self.assertTrue(self.server.stopping())

    def test_missing_first_proof_seals_the_gateway_without_relaunch(self):
        with (
            mock.patch("apple_live.subprocess.Popen") as launch,
            mock.patch("apple_live.listener", return_value=(live.HOST, 12346)),
            mock.patch("apple_live.verified_stream", side_effect=live.IsolationError) as verify,
        ):
            with self.assertRaises(live.IsolationError), self.server.admit():
                self.fail("Admitted without ownership")
            with self.assertRaises(live.RelayClosed), self.server.admit():
                self.fail("Retried missing ownership")
            launch.assert_called_once()
            verify.assert_called_once_with(self.server)
        self.assertFalse(self.server.admitted.is_set())
        self.assertTrue(self.server.failed.is_set())

    def test_service_starts_after_xcode_and_final_health_cannot_supply_missing_demand(self):
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")

        @contextlib.contextmanager
        def serving(server):
            launch.assert_called_once()
            wait.assert_not_called()
            yield

        with (
            mock.patch.dict(os.environ, environment),
            mock.patch.object(self.server, "fileno", return_value=83),
            mock.patch("website_icons.tempfile.TemporaryFile", return_value=io.BytesIO()),
            mock.patch("website_icons.subprocess.Popen") as launch,
            mock.patch("apple_live.serving", side_effect=serving) as serve,
            mock.patch("apple_live.wait_client", return_value=0) as wait,
            mock.patch("apple_live.health") as health,
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaises(live.IsolationError),
        ):
            launch.return_value.__enter__.return_value.returncode = 0
            icons.run_case(icons.IOS, self.server, Path("private"), b"private", ["xcodebuild", "test"])
        serve.assert_called_once_with(self.server)
        wait.assert_called_once_with(launch.return_value.__enter__.return_value, self.server.failed)
        health.assert_not_called()
        self.assertTrue(self.server.stopping())

    def test_failed_gateway_activation_drains_the_launched_client(self):
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")
        with (
            mock.patch.dict(os.environ, environment),
            mock.patch.object(self.server, "fileno", return_value=83),
            mock.patch("website_icons.tempfile.TemporaryFile", return_value=io.BytesIO()),
            mock.patch("website_icons.subprocess.Popen") as launch,
            mock.patch("apple_live.serving", side_effect=OSError("private")),
            mock.patch("apple_live.drain_client") as drain,
            mock.patch("apple_live.wait_client") as wait,
            mock.patch("apple_live.health") as health,
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaises(OSError),
        ):
            icons.run_case(icons.IOS, self.server, Path("private"), b"private", ["xcodebuild", "test"])
        launch.assert_called_once()
        drain.assert_called_once_with(launch.return_value.__enter__.return_value)
        wait.assert_not_called()
        health.assert_not_called()
        self.assertTrue(self.server.stopping())


class IconDiagnosticsTests(unittest.TestCase):
    def gateway(self):
        with mock.patch("apple_live.socketserver.ThreadingTCPServer.__init__", return_value=None):
            return live.Gateway((live.HOST, 0))

    def test_one_established_snapshot_classifies_each_rejected_proof(self):
        expected = f"{live.HOST}:12345->{live.HOST}:12346"
        for result, label, error in (
            ([], "connection-empty", live.IsolationError),
            (["private"], "connection-unmatched", live.IsolationError),
            ([expected, expected], "connection-duplicate", live.IsolationError),
            (live.IsolationError("private"), "connection-inspection", live.IsolationError),
            (subprocess.TimeoutExpired("private", 5), "connection-timeout", subprocess.TimeoutExpired),
        ):
            server = self.gateway()
            server.endpoint = (live.HOST, 12345)
            with (
                self.subTest(label=label),
                mock.patch("apple_live.sockets", side_effect=[result]) as lookup,
            ):
                with self.assertRaises(error):
                    live.verify_child_connection(server, (live.HOST, 12346))
                lookup.assert_called_once_with(server.child, "ESTABLISHED")
                self.assertEqual(server.admission_phase, label)

    def test_ownership_failure_is_not_relabelled_by_the_handler(self):
        server = self.gateway()
        server.endpoint = (live.HOST, 12345)
        upstream = mock.Mock()
        upstream.getpeername.return_value = server.endpoint
        with (
            mock.patch("apple_live.listener", return_value=server.endpoint),
            mock.patch("apple_live.connect_backend", return_value=contextlib.nullcontext(upstream)),
            mock.patch("apple_live.verify_connection", side_effect=live.IsolationError("private")),
            self.assertRaises(live.IsolationError),
            server.admit(),
        ):
            self.fail("Admitted an unverified stream")
        self.assertTrue(server.failed.is_set())
        server.handle_error(None, None)
        self.assertEqual(server.failure_phase, "connection-proof")

    def test_relay_failure_uses_a_fixed_label(self):
        server = self.gateway()
        with (
            mock.patch("apple_live.instance", return_value=contextlib.nullcontext(server)),
            contextlib.redirect_stdout(io.StringIO()) as console,
            self.assertRaises(SystemExit) as exit_status,
            icons.icon_server(None, None),
        ):
            try:
                raise ConnectionResetError("private")
            except ConnectionResetError:
                server.handle_error(None, None)
            raise SystemExit(1)
        self.assertTrue(server.failed.is_set())
        self.assertEqual(exit_status.exception.code, 1)
        self.assertEqual(console.getvalue().splitlines(), ["Icon phase gateway-setup", "Icon gateway failure relay-reset"])

    def test_an_unrelated_assertion_does_not_classify_a_build_error(self):
        output = io.BytesIO(b"iOSWebsiteIconTests.swift:12:34: error: private\nprivate XCTest XCTAssertTrue\n")
        with contextlib.redirect_stdout(io.StringIO()) as console:
            icons.diagnose_client(icons.IOS, output)
        self.assertEqual(console.getvalue().splitlines(), ["Icon diagnostic at iOSWebsiteIconTests.swift:12"])

    def test_attachment_export_failure_reports_only_the_phases_reached(self):
        case = {"nodeType": "Test Case", "nodeIdentifier": icons.IOS.case, "result": "Passed"}
        bundle = {"nodeType": "Unit test bundle", "name": icons.IOS.target, "children": [case]}
        error = subprocess.CalledProcessError(1, "private", stderr=b"private")
        with (
            mock.patch("ios_website_icons.ios.verified_tests", return_value=[bundle]),
            mock.patch("website_icons.subprocess.run", side_effect=error),
            contextlib.redirect_stdout(io.StringIO()) as console,
            self.assertRaises(subprocess.CalledProcessError),
        ):
            ios_website_icons.export(Path("private"), None, "private", "private")
        self.assertEqual(console.getvalue().splitlines(), [
            "Icon phase xcresult-destination",
            "Icon phase xcresult-case",
            "Icon phase attachment-export",
        ])

    def test_icon_client_failure_reports_only_bounded_tail_diagnostics_and_preserves_status(self):
        for review, message in ((icons.IOS, "Missing live response"), (icons.MAC, "Missing live icon response")):
            with self.subTest(suite=review.suite):
                self.assert_client_failure(review, message)

    def assert_client_failure(self, review, message):
        server = mock.Mock()
        server.stopping.return_value = False
        server.server_address = (live.HOST, 12345)
        client = mock.MagicMock()
        client.__enter__.return_value.returncode = -signal.SIGTERM
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")
        output = io.BytesIO(
            b"** BUILD FAILED **" + b"private" * 100
            + f"\n/private/{review.suite}.swift:228: error: XCTFail - {message}\n".encode()
            + f"{review.suite}.swift:12345: error: private\n".encode()
        )
        with (
            mock.patch.dict(os.environ, environment),
            mock.patch.object(icons, "DIAGNOSTIC_LIMIT", 192),
            mock.patch("website_icons.tempfile.TemporaryFile", return_value=output),
            mock.patch("website_icons.subprocess.Popen", return_value=client),
            mock.patch("apple_live.wait_client", return_value=1),
            mock.patch("apple_live.serving", return_value=contextlib.nullcontext()),
            contextlib.redirect_stdout(io.StringIO()) as console,
            self.assertRaises(SystemExit) as exit_status,
        ):
            icons.run_case(review, server, Path("private"), b"private", ["xcodebuild", "test"])
        self.assertEqual(exit_status.exception.code, 1)
        self.assertEqual(console.getvalue().splitlines(), [
            "Icon phase client",
            "Icon client exit -15 status 1",
            "Icon diagnostic fixture-assertion",
            "Icon diagnostic missing-response",
            f"Icon diagnostic at {review.suite}.swift:228",
        ])


class IconFixtureTests(unittest.TestCase):
    def test_build_and_test_reject_an_unexpected_base_command_or_selector(self):
        for base in (
            ["other", "test"],
            ["xcodebuild", "build"],
            ["xcodebuild", "test", "-only-testing:other"],
            ["xcodebuild", "test", "-skip-testing:other"],
        ):
            for review in (icons.IOS, icons.MAC):
                for action in ("build-for-testing", "test-without-building"):
                    with self.assertRaises(live.IsolationError):
                        icons.fixture_command(review, action, base)

    def test_one_build_precedes_two_short_lived_servers_and_shutdown_precedes_release(self):
        events = []
        servers = []
        commands = []
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")

        @contextlib.contextmanager
        def serve(binary, root, icon):
            server = mock.Mock()
            server.stopping.return_value = False
            server.server_address = (live.HOST, 12345 + len(servers))
            servers.append(server)
            events.append("open")
            yield server
            events.append("close")

        def invoke(review, command, root, env, *, pass_fds, failed, on_launch=None):
            self.assertEqual(review, icons.IOS)
            commands.append(command)
            events.append(command[1])
            if command[1] == "build-for-testing":
                self.assertEqual(env, environment)
                self.assertEqual(pass_fds, ())
                self.assertIsNone(failed)
                self.assertIsNone(on_launch)
                return
            server = servers[-1]
            on_launch()
            server.admitted.is_set.return_value = True
            self.assertEqual(pass_fds, (server.fileno(),))
            self.assertIs(failed, server.failed)
            self.assertEqual(env["TEST_RUNNER_RC_ICON_PORT"], str(server.server_address[1]))
            self.assertEqual(env["TEST_RUNNER_RC_ICON_DIGEST"], hashlib.sha256(b"icon").hexdigest())
            self.assertIn("-resultBundlePath", command)

        def simulator(action, *args, **kwargs):
            events.append(action)

        with (
            tempfile.TemporaryDirectory() as directory,
            mock.patch.dict(os.environ, environment),
            mock.patch("ios_website_icons.ios.simctl", simulator),
            mock.patch("website_icons.seeded_server", serve),
            mock.patch("website_icons.run_xcode", invoke),
            mock.patch("apple_live.serving", side_effect=lambda server: contextlib.nullcontext()) as serving,
            mock.patch("ios_website_icons.hosted.report"),
            mock.patch("apple_live.health") as health,
            mock.patch("ios_website_icons.export") as export,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            for model in (icons.ios.PRIMARY_MODEL, ios_website_icons.TABLET):
                device = {"name": model, "udid": model}
                ios_website_icons.exercise(Path(directory) / "private", device, None, b"icon")
        self.assertEqual(events, [
            "bootstatus", "build-for-testing", "open", "test-without-building", "shutdown", "close",
            "bootstatus", "open", "test-without-building", "shutdown", "close",
        ])
        self.assertEqual(health.call_count, 2)
        self.assertEqual(serving.call_count, 2)
        self.assertEqual(export.call_count, 2)
        models = (icons.ios.PRIMARY_MODEL, icons.ios.PRIMARY_MODEL, ios_website_icons.TABLET)
        for command, model in zip(commands, models, strict=True):
            self.assertEqual(command[command.index("-destination") + 1], f"id={model}")
            self.assertEqual(command[command.index("-derivedDataPath") + 1], icons.ios.DERIVED_DATA)
            self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
            self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG WEBSITE_ICON_REVIEW", command)
            selected = [arg for arg in command if str(arg).startswith("-only-testing")]
            self.assertEqual(selected, [f"-only-testing:{icons.IOS.target}/{icons.IOS.case.removesuffix('()')}"])

    def test_failed_build_shuts_down_without_starting_a_server_or_exporting(self):
        device = {"name": icons.ios.PRIMARY_MODEL, "udid": "private"}
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")
        with (
            tempfile.TemporaryDirectory() as directory,
            mock.patch.dict(os.environ, environment),
            mock.patch("ios_website_icons.ios.simctl") as simulator,
            mock.patch("website_icons.seeded_server") as serve,
            mock.patch("ios_website_icons.hosted.report"),
            mock.patch("ios_website_icons.export") as export,
            mock.patch("website_icons.subprocess.Popen") as launch,
            mock.patch("apple_live.wait_client", return_value=65),
            contextlib.redirect_stdout(io.StringIO()),
            self.assertRaises(SystemExit) as exit_status,
        ):
            launch.return_value.__enter__.return_value.returncode = 65
            ios_website_icons.exercise(Path(directory) / "private", device, None, b"icon")
        self.assertEqual(exit_status.exception.code, 65)
        self.assertEqual([call.args[0] for call in simulator.call_args_list], ["bootstatus", "shutdown"])
        launch.assert_called_once()
        serve.assert_not_called()
        export.assert_not_called()


class LiveResultsTests(unittest.TestCase):
    def test_oversized_success_never_accepts_a_complete_prefix(self):
        data = passing_output().encode()
        with mock.patch.object(live, "OUTPUT_LIMIT", len(data)):
            self.assertEqual(live.client_result(0, io.BytesIO(data)), (0, passing_output()))
            output = io.BytesIO(data + b"unexpected trailer")
            self.assertEqual(live.client_result(0, output), (0, None))
            self.assertEqual(output.tell(), len(data) + 1)

    def test_failed_or_cancelled_client_never_reads_output(self):
        output = mock.Mock()
        for status in (37, 124, 143):
            self.assertEqual(live.client_result(status, output), (status, None))
        with mock.patch.object(live, "cancel_signal", signal.SIGTERM):
            self.assertEqual(live.client_result(0, output), (143, None))
            self.assertEqual(live.client_result(37, output), (37, None))
        output.read.assert_not_called()
        output.seek.assert_not_called()

    def test_only_fixed_names_and_totals_reach_the_report(self):
        messages = []
        self.assertTrue(live.complete("private prefix\n" + passing_output() + "\nprivate suffix", messages.append))
        self.assertEqual(len(messages), 6)
        self.assertIn(f"apple_seed_e2e/{live.SEED} passed", messages)
        for case in live.KIT_LIVE_CASES:
            self.assertIn(f"{case} passed", messages)
        self.assertNotIn("private", "\n".join(messages))

    def test_serial_swift_results_accept_fractional_durations_and_color(self):
        output = passing_output().replace("1 second.", "0.001 seconds.")
        output = output.replace("✔", "\x1b[32m✔\x1b[0m")
        self.assertTrue(live.complete(output, lambda _: None))

    def test_plain_and_apple_markers_preserve_all_six_verified_results(self):
        expected = [f"apple_seed_e2e/{live.SEED} passed"]
        expected.extend(f"{case} passed" for case in sorted(live.KIT_LIVE_CASES))
        for start, passed in (("", ""), ("􀟈 ", "􁁛 ")):
            with self.subTest(start=start):
                output = passing_output().replace("◇ ", start).replace("✔ ", passed)
                output = output.replace("1 second.", "<0.001 seconds.")
                messages = []
                self.assertTrue(live.complete(output, messages.append))
                self.assertEqual(messages, expected)

    def test_ambiguous_swift_events_cannot_produce_individual_success(self):
        output = passing_output()
        case = "VaultStoreLiveWriteTests/createdItemReachesTheServer()"
        name = case.split("/")[1]
        start = f"◇ Test {name} started."
        passed = f"✔ Test {name} passed after 1 second."
        for label, extra in (
            ("duplicate start", start),
            ("duplicate pass", passed),
            ("skip", f"➜ Test {name} skipped."),
            ("failure", f"Test {name} failed after 1 second."),
            ("issue", f"Test {name} recorded an issue at private location"),
            ("external start", f"private diagnostic: {start}"),
            ("external pass", f"private diagnostic: {passed}"),
        ):
            for position, invalid in (
                ("inside", output.replace(start, f"{start}\n{extra}")),
                ("before", f"{extra}\n{output}"),
                ("after", f"{output}\n{extra}"),
            ):
                with self.subTest(event=label, position=position):
                    messages = []
                    self.assertFalse(live.complete(invalid, messages.append))
                    self.assertIn(f"apple_seed_e2e/{live.SEED} passed", messages)
                    self.assertIn(f"{case} missing or failed", messages)
                    for required in live.KIT_LIVE_CASES:
                        self.assertNotIn(f"{required} passed", messages)
                    self.assertNotIn("private", "\n".join(messages))

    def test_duplicate_pass_does_not_report_the_required_case_as_passed(self):
        case = "VaultStoreLiveWriteTests/createdItemReachesTheServer()"
        output = passing_output() + "\n✔ Test createdItemReachesTheServer() passed after 0.001 seconds."
        messages = []
        self.assertFalse(live.complete(output, messages.append))
        self.assertIn(f"{case} missing or failed", messages)

    def test_live_cases_must_start_and_finish_once_in_their_own_suite(self):
        output = passing_output()
        write = "createdItemReachesTheServer()"
        read = "signsInSyncsAndListsTheSeededLogin()"
        started = f"◇ Test {write} started."
        passed = f"✔ Test {write} passed after 1 second."
        swapped = output.replace(write, "swap()").replace(read, write).replace("swap()", read)
        for invalid in (
            swapped,
            output.replace(write, read),
            output.replace(started, ""),
            output.replace(started, f"{started}\n{started}"),
            output.replace(started, "◇ Test other() started."),
            output.replace(passed, f"{passed}\n{passed}"),
            output.replace(passed, f"private diagnostic: {passed}"),
            output.replace(passed, "") + "\n" + passed,
            output.replace("◇ Suite VaultStoreLiveWriteTests started.", "◇ Suite OtherTests started."),
        ):
            messages = []
            self.assertFalse(live.complete(invalid, messages.append))
            self.assertNotIn(f"VaultStoreLiveWriteTests/{write} passed", messages)
            self.assertNotIn("private", "\n".join(messages))

    def test_incomplete_or_contradictory_live_results_never_pass(self):
        output = passing_output()
        for invalid in (
            "",
            output.replace("... ok", "... ignored"),
            output.replace("0 ignored", "1 ignored"),
            output.replace("5 tests", "4 tests"),
            output.replace("2 suites", "1 suites"),
            output + "\nTest run with 5 tests in 2 suites passed",
            output.replace("✔ Suite VaultStoreLiveTests", "✔ Suite UnrelatedTests"),
            output.replace("✔ Test createdItemReachesTheServer()", "✔ Test other()"),
            output + "\n✘ Test createdItemReachesTheServer() recorded an issue",
            output + "\n✘ Suite VaultStoreLiveTests failed after 2 seconds.",
            output + "\n➜ Test other() skipped.",
            output + "\n✔ Test other() passed after 1 second.",
            output + "\n✔ Test other(with:) passed after 1 second.",
            output + "\n" + output,
        ):
            self.assertFalse(live.complete(invalid, lambda _: None))
        for case in live.KIT_LIVE_CASES:
            name = case.split("/")[1]
            skipped = output.replace(f"{name} passed after 1 second.", f"{name} skipped.")
            self.assertFalse(live.complete(skipped, lambda _: None))
