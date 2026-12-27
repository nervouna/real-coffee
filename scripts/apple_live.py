import contextlib
import http.client
import os
import re
import select
import signal
import socket
import socketserver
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


def verify_connection(server, client, timeout=3):
    expected = f"{HOST}:{server.endpoint[1]}->{HOST}:{client[1]}"
    deadline = time.monotonic() + timeout
    while client[0] == HOST:
        if sockets(server.child, "ESTABLISHED").count(expected) == 1:
            return
        if time.monotonic() >= deadline:
            break
        time.sleep(0.05)
    raise IsolationError


@contextlib.contextmanager
def verified_stream(server):
    if server.failed.is_set() or listener(server.child, 0) != server.endpoint:
        raise IsolationError
    with socket.create_connection(server.endpoint, timeout=5) as stream:
        if stream.getpeername() != server.endpoint:
            raise IsolationError
        verify_connection(server, stream.getsockname())
        yield stream


class Relay(socketserver.BaseRequestHandler):
    def handle(self):
        with verified_stream(self.server) as upstream:
            self.request.settimeout(15)
            peers = {self.request: upstream, upstream: self.request}
            while not self.server.failed.is_set():
                ready, _, _ = select.select(list(peers), [], [], 15)
                if not ready:
                    return
                for source in ready:
                    data = source.recv(65536)
                    if not data:
                        return
                    peers[source].sendall(data)


class Gateway(socketserver.ThreadingTCPServer):
    def handle_error(self, request, client_address):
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
def instance(binary, root, port=0):
    require_hosted()
    with tempfile.TemporaryDirectory(dir=root) as temp, Gateway((HOST, port), Relay) as server:
        server.data = Path(temp)
        server.failed = threading.Event()
        server.child = subprocess.Popen(
            [binary], cwd=temp, env=server_environment(server.data, server.server_address[1]),
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        try:
            server.endpoint = listener(server.child, 60)
            thread = threading.Thread(target=server.serve_forever, args=(0.1,))
            thread.start()
            try:
                health(server)
                yield server
            finally:
                server.shutdown()
                thread.join()
        finally:
            stop(server.child)
    if server.failed.is_set() or server.data.exists():
        raise IsolationError


def endpoint():
    require_hosted()
    with socket.socket(fileno=int(os.environ["RC_APPLE_LIVE_FD"])) as guard:
        if (guard.family != socket.AF_INET or guard.type != socket.SOCK_STREAM
                or guard.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN) != 1):
            raise IsolationError
        host, port = guard.getsockname()
        if host != HOST or not 1024 <= port <= 65535:
            raise IsolationError
        return f"http://{HOST}:{port}"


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


def run_client(server, root):
    fd = server.fileno()
    env = client_environment(root)
    env["RC_APPLE_LIVE_FD"] = str(fd)
    with subprocess.Popen(
        ["./scripts/test-e2e.sh", "--apple"], env=env, pass_fds=(fd,),
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        start_new_session=True, text=True, errors="replace",
    ) as process:
        try:
            output, _ = process.communicate(timeout=5550)
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=5)
    return process.returncode, output


def complete(output, emit):
    seed = re.findall(rf"^test {SEED} \.\.\. (\w+)$", output, re.M)
    rust = re.findall(r"^test result: (.+?); finished in ", output, re.M)
    valid = seed == ["ok"] and rust == ["ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out"]
    emit(f"apple_seed_e2e/{SEED} passed" if valid else "apple_seed_e2e missing or failed")
    cases = re.findall(r"\bTest (?!run with )(.+?) passed after ", output)
    for case in sorted(KIT_LIVE_CASES):
        _, name = case.split("/")
        if cases.count(name) == 1:
            emit(f"{case} passed")
        else:
            emit(f"{case} missing or failed")
            valid = False
    suites = re.findall(r"\bSuite (\w+) passed after ", output)
    counts = re.findall(r"\bTest run with (\d+) tests in (\d+) suites passed\b", output)
    if (len(cases) != len(KIT_LIVE_CASES) or sorted(suites) != sorted(SUITES)
            or counts != [(str(len(KIT_LIVE_CASES)), str(len(SUITES)))]
            or re.search(r"✘|\b(?:Test|Suite) .+ (?:skipped|failed|recorded an issue)\b", output)):
        return False
    return valid


def exercise(binary, root, emit=report):
    status = None
    try:
        with tempfile.TemporaryDirectory(dir=root) as temp:
            with instance(binary, Path(temp)) as server:
                emit("Native Vaultwarden listening on verified loopback")
                status, output = run_client(server, Path(temp))
                valid = complete(output, emit)
                health(server)
        if Path(temp).exists():
            raise IsolationError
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
    raise InterruptedError


def main():
    try:
        if sys.argv[1:] == ["endpoint"]:
            print(endpoint())
            return 0
        if sys.argv[1:] != ["run"]:
            return 2
        binary = hosted_binary()
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            signal.signal(sig, interrupted)
        return exercise(binary, binary.parent)
    except (IsolationError, OSError, KeyError, ValueError, subprocess.SubprocessError, http.client.HTTPException):
        print("Apple live configuration or execution failed", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
