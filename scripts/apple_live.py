import contextlib
import errno
import http.client
import os
import re
import select
import signal
import socket
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

from hosted import KIT_LIVE_CASES, report

HOST = "127.0.0.1"
SUITES = ("VaultStoreLiveTests", "VaultStoreLiveWriteTests")
SEED = "seeds_apple_e2e_account_with_one_login"
OUTPUT_LIMIT = 8 * 1024 * 1024
cancel_signal = None
RUNNER = {
    "GITHUB_ACTIONS": "true",
    "GITHUB_JOB": "apple-live",
    "GITHUB_REPOSITORY": "nervouna/real-coffee",
    "RUNNER_ENVIRONMENT": "github-hosted",
    "RUNNER_OS": "macOS",
    "RUNNER_ARCH": "ARM64",
}


class IsolationError(Exception):
    pass


def require_hosted():
    if sys.platform != "darwin" or any(os.environ.get(k) != v for k, v in RUNNER.items()):
        raise IsolationError


def hosted_binary():
    require_hosted()
    root = Path(os.environ["RC_APPLE_LIVE_ROOT"])
    binary = root / "vaultwarden"
    if (root.parent.resolve() != Path(os.environ["RUNNER_TEMP"]).resolve()
            or not re.fullmatch(r"rc-live\.[a-zA-Z0-9]{8}", root.name)
            or root.is_symlink() or root.stat().st_mode & 0o077
            or binary.is_symlink() or not binary.is_file()):
        raise IsolationError
    return binary


def server_environment(data, port):
    return {
        "PATH": "/usr/bin:/bin",
        "HOME": str(data),
        "TMPDIR": str(data),
        "DATA_FOLDER": str(data),
        "DOMAIN": f"http://{HOST}:{port}",
        "ROCKET_ADDRESS": HOST,
        "ROCKET_PORT": "0",
        "WEB_VAULT_ENABLED": "false",
        "ENABLE_WEBSOCKET": "false",
        "DISABLE_ICON_DOWNLOAD": "true",
        "JOB_POLL_INTERVAL_MS": "0",
        "SIGNUPS_ALLOWED": "true",
    }


def sockets(child, state):
    if child.poll() is not None:
        raise IsolationError
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", str(child.pid), "-iTCP", f"-sTCP:{state}", "-Fpn"],
        capture_output=True, text=True, timeout=5,
    )
    if child.poll() is not None:
        raise IsolationError
    if result.returncode == 1 and not result.stdout and not result.stderr:
        return []
    lines = result.stdout.splitlines()
    if result.returncode or [s for s in lines if s.startswith("p")] != [f"p{child.pid}"]:
        raise IsolationError
    return [s[1:] for s in lines if s.startswith("n")]


def listener(child, timeout):
    deadline = time.monotonic() + timeout
    while True:
        names = sockets(child, "LISTEN")
        if names:
            if len(names) != 1 or not re.fullmatch(r"127\.0\.0\.1:[1-9][0-9]{0,4}", names[0]):
                raise IsolationError
            return HOST, int(names[0].split(":")[1])
        if time.monotonic() >= deadline:
            raise IsolationError
        time.sleep(0.1)


def verify_local_connection(stream, endpoint):
    fd = stream.fileno()
    if fd < 3 or stream.family != socket.AF_INET or stream.type != socket.SOCK_STREAM:
        raise IsolationError
    client = stream.getsockname()
    if client[0] != HOST or not 1024 <= client[1] <= 65535:
        raise IsolationError
    if endpoint[0] != HOST or not 1 <= endpoint[1] <= 65535 or endpoint == client:
        raise IsolationError
    pid = os.getpid()
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-d", str(fd),
         "-i4TCP", "-sTCP:ESTABLISHED", "-FpftPnT", "-Ts"],
        capture_output=True, text=True, timeout=5,
    )
    fields = result.stdout.splitlines()
    if result.returncode or result.stderr or fields[:2] != [f"p{pid}", f"f{fd}"]:
        raise IsolationError
    name = f"n{HOST}:{client[1]}->{HOST}:{endpoint[1]}"
    if sorted(fields[2:]) != sorted(["tIPv4", "PTCP", name, "TST=ESTABLISHED"]):
        raise IsolationError
    if stream.fileno() != fd or stream.getsockname() != client or stream.getpeername() != endpoint:
        raise IsolationError
    return client


def verify_child_connection(server, client):
    server.require_open()
    expected = f"{HOST}:{server.endpoint[1]}->{HOST}:{client[1]}"
    if client[0] != HOST:
        server.admission_phase = "connection-client"
        raise IsolationError
    try:
        names = sockets(server.child, "ESTABLISHED")
    except subprocess.TimeoutExpired:
        server.admission_phase = "connection-timeout"
        raise
    except (IsolationError, OSError, subprocess.SubprocessError):
        server.admission_phase = "connection-inspection"
        raise
    matches = names.count(expected)
    if matches != 1:
        if not names:
            server.admission_phase = "connection-empty"
        elif matches == 0:
            server.admission_phase = "connection-unmatched"
        else:
            server.admission_phase = "connection-duplicate"
        raise IsolationError


def verify_connection(server, stream):
    server.require_open()
    if server.child.poll() is not None:
        server.admission_phase = "connection-exited"
        raise IsolationError
    server.admission_phase = "gateway-descriptor"
    endpoint = server.endpoint
    client = verify_local_connection(stream, endpoint)
    if server.endpoint != endpoint:
        raise IsolationError
    server.admission_phase = "connection-proof"
    verify_child_connection(server, client)


@contextlib.contextmanager
def connect_backend(port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as stream:
        stream.settimeout(5)
        stream.connect((HOST, port))
        yield stream


@contextlib.contextmanager
def verified_stream(server):
    server.require_open()
    server.admission_phase = "listener-proof"
    endpoint = listener(server.child, 0)
    if endpoint != server.endpoint:
        raise IsolationError
    server.require_open()
    server.admission_phase = "backend-connect"
    with connect_backend(endpoint[1]) as stream:
        server.admission_phase = "peer-proof"
        if stream.getpeername() != endpoint or server.endpoint != endpoint:
            raise IsolationError
        server.admission_phase = "connection-proof"
        verify_connection(server, stream)
        yield stream


class RelayClosed(Exception):
    pass


class Relay(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            with self.server.track(self.request), self.server.admit() as upstream:
                with self.server.track(upstream):
                    self.forward(upstream)
        except RelayClosed:
            return

    def forward(self, upstream):
        self.request.settimeout(15)
        peers = {self.request: upstream, upstream: self.request}
        while not self.server.stopping():
            ready, _, _ = select.select(list(peers), [], [], 15)
            if not ready or self.server.stopping():
                return
            for source in ready:
                data = source.recv(65536)
                if not data or self.server.stopping():
                    return
                peers[source].sendall(data)


class Gateway(socketserver.ThreadingTCPServer):
    def __init__(self, address):
        self.failed = threading.Event()
        self.failure_phase = None
        self.admission_phase = "admission"
        self.closing = threading.Event()
        self.streams = set()
        self.guard = threading.Lock()
        self.admission = threading.Lock()
        self.child = None
        self.on_demand_binary = None
        self.admitted = threading.Event()
        super().__init__(address, Relay)

    def stopping(self):
        if self.on_demand_binary is not None and cancel_signal is not None:
            self.closing.set()
        return self.closing.is_set() or self.failed.is_set()

    def require_open(self):
        if self.stopping():
            raise RelayClosed

    @contextlib.contextmanager
    def admit(self):
        with contextlib.ExitStack() as lifetime:
            with self.admission:
                self.require_open()
                try:
                    if self.on_demand_binary is not None and self.child is None:
                        self.admission_phase = "backend-launch"
                        start_backend(self, self.on_demand_binary)
                        self.require_open()
                    stream = lifetime.enter_context(verified_stream(self))
                    if self.on_demand_binary is not None:
                        self.require_open()
                        self.admitted.set()
                except RelayClosed:
                    raise
                except Exception:
                    self.failure_phase = self.admission_phase
                    self.failed.set()
                    raise
            yield stream

    @contextlib.contextmanager
    def track(self, stream):
        with self.guard:
            self.require_open()
            self.streams.add(stream)
        try:
            yield
        finally:
            with self.guard:
                self.streams.remove(stream)

    def server_close(self):
        self.closing.set()
        with self.guard:
            for stream in self.streams:
                try:
                    stream.shutdown(socket.SHUT_RDWR)
                except OSError as error:
                    if error.errno != errno.ENOTCONN:
                        self.failed.set()
        super().server_close()

    def handle_error(self, request, client_address):
        with self.admission:
            if not self.failed.is_set():
                self.failure_phase = {
                    ConnectionResetError: "relay-reset",
                    BrokenPipeError: "relay-broken-pipe",
                    TimeoutError: "relay-timeout",
                }.get(type(sys.exc_info()[1]), "relay")
            self.failed.set()


def health(server):
    client = http.client.HTTPConnection(*server.server_address, timeout=12)
    try:
        client.request("GET", "/alive")
        response = client.getresponse()
        response.read()
        if response.status != 200:
            raise IsolationError
    finally:
        client.close()


def stop(child):
    if child.poll() is not None:
        raise IsolationError
    child.terminate()
    try:
        code = child.wait(timeout=15)
    except subprocess.TimeoutExpired:
        child.kill()
        child.wait(timeout=5)
        raise IsolationError from None
    if code not in (0, -signal.SIGTERM):
        raise IsolationError


@contextlib.contextmanager
def serving(server):
    server.socket.setblocking(False)
    thread = threading.Thread(target=server.serve_forever, args=(0.1,))
    thread.start()
    try:
        yield
    finally:
        server.shutdown()
        thread.join()


@contextlib.contextmanager
def accepting(server):
    with serving(server):
        health(server)
        yield


def start_backend(server, binary):
    server.child = subprocess.Popen(
        [binary], cwd=server.data, env=server_environment(server.data, server.server_address[1]),
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    server.endpoint = listener(server.child, 60)


@contextlib.contextmanager
def instance(binary, root, port=0, *, on_demand=False):
    require_hosted()
    with tempfile.TemporaryDirectory(dir=root) as temp:
        server = Gateway((HOST, port))
        completed = False
        try:
            with server:
                server.data = Path(temp)
                if on_demand:
                    server.on_demand_binary = binary
                    yield server
                    if server.child is None or not server.admitted.is_set():
                        raise IsolationError
                else:
                    start_backend(server, binary)
                    with accepting(server):
                        yield server
            completed = True
        finally:
            if server.child is not None:
                try:
                    stop(server.child)
                except (IsolationError, OSError, subprocess.SubprocessError):
                    if completed:
                        raise
    if server.failed.is_set() or server.data.exists():
        raise IsolationError


def listening_address(guard):
    fd = guard.fileno()
    if fd < 3 or guard.family != socket.AF_INET or guard.type != socket.SOCK_STREAM:
        raise IsolationError
    host, port = guard.getsockname()
    if host != HOST or not 1024 <= port <= 65535:
        raise IsolationError
    pid = os.getpid()
    result = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-d", str(fd),
         "-i4TCP", "-sTCP:LISTEN", "-FpftPnT", "-Ts"],
        capture_output=True, text=True, timeout=5,
    )
    fields = result.stdout.splitlines()
    if result.returncode or fields[:2] != [f"p{pid}", f"f{fd}"]:
        raise IsolationError
    expected = ["tIPv4", "PTCP", f"n{host}:{port}", "TST=LISTEN"]
    if sorted(fields[2:]) != sorted(expected):
        raise IsolationError
    return host, port


def endpoint():
    require_hosted()
    with socket.socket(fileno=int(os.environ["RC_APPLE_LIVE_FD"])) as guard:
        host, port = listening_address(guard)
        return f"http://{host}:{port}"


def client_environment(root):
    require_hosted()
    return {
        **{key: os.environ[key] for key in RUNNER},
        "PATH": os.environ["PATH"],
        "HOME": str(root),
        "CFFIXED_USER_HOME": str(root),
        "TMPDIR": str(root),
        "RUSTUP_HOME": os.environ.get("RUSTUP_HOME", str(Path.home() / ".rustup")),
        "RUSTUP_TOOLCHAIN": "stable",
        "CARGO_HOME": str(root / "cargo"),
        "CARGO_TARGET_DIR": str(root / "target"),
        "CARGO_BUILD_JOBS": "2",
        "CARGO_PROFILE_DEV_DEBUG": "0",
        "CARGO_TERM_COLOR": "never",
        "DEVELOPER_DIR": os.environ["DEVELOPER_DIR"],
        "NO_PROXY": HOST,
        "no_proxy": HOST,
        "RC_VW_BACKEND": "apple-live",
    }


def run_stage(args):
    require_hosted()
    seconds, separator, *command = args
    if separator != "--" or not command or int(seconds) <= 0:
        raise IsolationError
    try:
        status = subprocess.run(command, timeout=int(seconds)).returncode
    except subprocess.TimeoutExpired:
        return 124
    return 128 - status if status < 0 else status


def drain_client(process):
    if process.returncode is not None:
        raise IsolationError
    try:
        os.killpg(process.pid, signal.SIGTERM)
        time.sleep(1)
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    process.wait(timeout=2)
    deadline = time.monotonic() + 2
    while True:
        try:
            os.killpg(process.pid, 0)
        except ProcessLookupError:
            return
        except PermissionError:
            pass
        if time.monotonic() >= deadline:
            raise IsolationError
        time.sleep(0.05)


def wait_client(process, failed=None):
    deadline = time.monotonic() + 5550
    timed_out = False
    try:
        with contextlib.closing(select.kqueue()) as queue:
            event = select.kevent(
                process.pid, filter=select.KQ_FILTER_PROC,
                flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT, fflags=select.KQ_NOTE_EXIT,
            )
            try:
                queue.control([event], 0, 0)
            except ProcessLookupError:
                pass
            else:
                while cancel_signal is None:
                    if failed is not None and failed.is_set():
                        break
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        timed_out = True
                        break
                    if queue.control(None, 1, min(0.1, remaining)):
                        break
    finally:
        drain_client(process)
    if cancel_signal is not None:
        return 128 + cancel_signal
    if timed_out:
        return 124
    if failed is not None and failed.is_set():
        return process.returncode if process.returncode > 0 else 1
    return process.returncode


def client_result(status, output):
    if status:
        return status, None
    if cancel_signal is not None:
        return 128 + cancel_signal, None
    output.seek(0)
    data = output.read(OUTPUT_LIMIT + 1)
    if len(data) > OUTPUT_LIMIT:
        return 0, None
    return 0, data.decode(errors="replace")


def run_client(server, root):
    if signal.getsignal(signal.SIGCHLD) != signal.SIG_DFL:
        raise IsolationError
    if cancel_signal is not None:
        return 128 + cancel_signal, None
    if server.failed.is_set():
        raise IsolationError
    fd = server.fileno()
    env = client_environment(root)
    env["RC_APPLE_LIVE_FD"] = str(fd)
    with tempfile.TemporaryFile(dir=root) as output:
        process = subprocess.Popen(
            ["./scripts/test-e2e.sh", "--apple"], env=env, pass_fds=(fd,),
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        return client_result(wait_client(process, server.failed), output)


def swift_results(output):
    started = re.compile(r"(?:[◇􀟈] +)?(Test|Suite) (.+) started\.")
    passed = re.compile(r"(?:[✔􁁛] +)?(Test|Suite) (.+) passed after <?[0-9]+(?:\.[0-9]+)? seconds?\.")
    total = f"run with {len(KIT_LIVE_CASES)} tests in {len(SUITES)} suites"
    suite = test = None
    suites = []
    cases = []
    running = finished = False
    valid = True
    for line in output.splitlines():
        start = started.fullmatch(line)
        event = start or passed.fullmatch(line)
        if not event:
            if re.search(r"\b(?:Test|Suite) .+ (?:started\.|passed after )", line):
                valid = False
            continue
        kind, name = event.groups()
        if start and (kind, name) == ("Test", "run") and not running and not finished:
            running = True
        elif not running:
            valid = False
        elif kind == "Suite":
            if start and suite is None:
                suite = name
            elif not start and name == suite and test is None:
                suites.append(suite)
                suite = None
            else:
                valid = False
        elif start and suite is not None and test is None:
            test = name
        elif not start and name == test:
            cases.append(f"{suite}/{test}")
            test = None
        elif not start and name == total and suite is None:
            running = False
            finished = True
        else:
            valid = False
    return cases, valid and finished and sorted(suites) == sorted(SUITES) and sorted(cases) == sorted(KIT_LIVE_CASES)


def complete(output, emit):
    output = re.sub(r"\x1b\[[0-9;]*m", "", output)
    seed = re.findall(rf"^test {SEED} \.\.\. (\w+)$", output, re.M)
    rust = re.findall(r"^test result: (.+?); finished in ", output, re.M)
    valid = seed == ["ok"] and rust == ["ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out"]
    emit(f"apple_seed_e2e/{SEED} passed" if valid else "apple_seed_e2e missing or failed")
    cases, swift_valid = swift_results(output)
    names = re.findall(r"\bTest (?!run with )(.+?) passed after ", output)
    counts = re.findall(r"\bTest run with (\d+) tests in (\d+) suites passed\b", output)
    if (len(names) != len(KIT_LIVE_CASES) or counts != [(str(len(KIT_LIVE_CASES)), str(len(SUITES)))]
            or re.search(r"✘|\b(?:Test|Suite) .+ (?:skipped|failed|recorded an issue)\b", output)):
        swift_valid = False
    for case in sorted(KIT_LIVE_CASES):
        _, name = case.split("/")
        if swift_valid and cases.count(case) == 1 and names.count(name) == 1:
            emit(f"{case} passed")
        else:
            emit(f"{case} missing or failed")
            valid = False
    return valid and swift_valid


def require_entry(parent, name, expected):
    current = os.lstat(name, dir_fd=parent)
    if not os.path.samestat(current, expected) or current.st_uid != os.getuid():
        raise IsolationError


def remove_home_contents(directory, protected):
    parent = os.fstat(directory)
    for name in os.listdir(directory):
        entry = os.lstat(name, dir_fd=directory)
        if entry.st_dev != parent.st_dev or entry.st_uid != os.getuid():
            raise IsolationError
        expected = protected.get((parent.st_ino, name))
        if expected is not None and not os.path.samestat(entry, expected):
            raise IsolationError
        if not stat.S_ISDIR(entry.st_mode):
            os.unlink(name, dir_fd=directory)
            continue
        child = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=directory)
        try:
            if not os.path.samestat(os.fstat(child), entry):
                raise IsolationError
            remove_home_contents(child, protected)
            require_entry(directory, name, entry)
            os.rmdir(name, dir_fd=directory)
        finally:
            os.close(child)


@contextlib.contextmanager
def client_home(root):
    require_hosted()
    with contextlib.ExitStack() as handles:
        workspace = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
        handles.callback(os.close, workspace)
        workspace_entry = os.fstat(workspace)
        if workspace_entry.st_mode & 0o077 or workspace_entry.st_uid != os.getuid():
            raise IsolationError
        entries = []

        def hold(parent, name, flags):
            child = os.open(name, flags | os.O_NOFOLLOW, 0o600, dir_fd=parent)
            handles.callback(os.close, child)
            entry = os.fstat(child)
            if entry.st_dev != workspace_entry.st_dev or entry.st_uid != os.getuid():
                raise IsolationError
            entries.append((parent, name, entry))
            return child

        home = Path(tempfile.mkdtemp(dir=root))
        home_fd = hold(workspace, home.name, os.O_DIRECTORY)
        home_entry = os.fstat(home_fd)
        parent = home_fd
        for name in ("Library", "Developer", "DVTDownloads", "MetalToolchain"):
            os.mkdir(name, 0o700, dir_fd=parent)
            parent = hold(parent, name, os.O_DIRECTORY)
        hold(parent, "mounts", os.O_CREAT | os.O_EXCL)
        try:
            yield home
        finally:
            require_entry(None, root, workspace_entry)
            protected = {}
            for parent, name, entry in entries:
                require_entry(parent, name, entry)
                protected[os.fstat(parent).st_ino, name] = entry
            retired = Path(tempfile.mkdtemp(dir=root))
            os.rename(home.name, retired.name, src_dir_fd=workspace, dst_dir_fd=workspace)
            require_entry(workspace, retired.name, home_entry)
            remove_home_contents(home_fd, protected)
            require_entry(workspace, retired.name, home_entry)
            os.rmdir(retired.name, dir_fd=workspace)
            for name in (home.name, retired.name):
                try:
                    os.lstat(name, dir_fd=workspace)
                except FileNotFoundError:
                    continue
                raise IsolationError


def exercise(binary, root, emit=report):
    status = None
    try:
        with client_home(root) as home:
            with instance(binary, root) as server:
                emit("Native Vaultwarden listening on verified loopback")
                status, output = run_client(server, home)
                if server.failed.is_set():
                    raise IsolationError
                valid = False
                if not status and output is None:
                    emit("Apple live output exceeds the evidence limit")
                elif not status and cancel_signal is None:
                    valid = complete(output, emit)
                    health(server)
    except subprocess.TimeoutExpired:
        emit("Apple live process deadline exceeded")
        return status or 124
    except (IsolationError, OSError, subprocess.SubprocessError, http.client.HTTPException):
        emit("Apple live setup, ownership or cleanup failed")
        return status or 1
    emit("Apple live server and disposable storage removed")
    if status:
        emit(f"Apple live harness failed with exit {status}")
        return status
    if not valid:
        emit("Incomplete Apple live evidence")
        return 1
    emit("Apple live seed 1/1 and RealCoffeeKit 5/5 passed, zero skips")
    return 0


def interrupted(signum, frame):
    global cancel_signal
    if cancel_signal is None:
        cancel_signal = signum


def main():
    try:
        if sys.argv[1:] == ["endpoint"]:
            print(endpoint())
            return 0
        if sys.argv[1:2] == ["stage"]:
            return run_stage(sys.argv[2:])
        if sys.argv[1:] != ["run"]:
            return 2
        binary = hosted_binary()
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, interrupted)
        status = exercise(binary, binary.parent)
        if cancel_signal is not None and not status:
            return 128 + cancel_signal
        return status
    except (IsolationError, OSError, KeyError, ValueError, subprocess.SubprocessError, http.client.HTTPException):
        print("Apple live configuration or execution failed", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
