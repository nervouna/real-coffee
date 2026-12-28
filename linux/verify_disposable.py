import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import time
from contextlib import ExitStack
from pathlib import Path

from fixture_client import TESTS, Failure, require, stage_outcome

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from vw_docker import IMAGE, docker, remaining


SIGNALS = (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)
stop_deadline = None


def interrupted(signum, frame):
    global stop_deadline
    if stop_deadline is None:
        stop_deadline = time.monotonic() + 8
        raise InterruptedError


class CancelledCreate(Exception):
    def __init__(self, resource):
        super().__init__("Interrupted disposable creation")
        self.resource = resource


class Resource:
    def __init__(self, kind):
        self.kind = kind
        self.label = f"io.damao.realcoffee.linux.{kind}={secrets.token_hex(24)}"
        self.pattern = r"[a-f0-9]{64}" if kind == "container" else r"sha256:[a-f0-9]{64}"
        self.identifier = None

    def inventory(self, deadline):
        found = docker(
            self.kind, "ls", "--all", "--quiet", "--no-trunc", "--filter", f"label={self.label}",
            timeout=remaining(deadline, 2),
        )
        identifiers = set(found.splitlines())
        require(len(identifiers) <= 1 and all(re.fullmatch(self.pattern, cid) for cid in identifiers))
        return identifiers

    def __enter__(self):
        require(not self.inventory(None))
        return self

    def claim(self, identifier):
        require(re.fullmatch(self.pattern, identifier))
        self.identifier = identifier
        require(self.inventory(None) == {identifier})
        return identifier

    def cleanup(self):
        deadline = stop_deadline or time.monotonic() + 6
        settling = time.monotonic() + 3
        while True:
            found = self.inventory(deadline)
            if found:
                identifier, = found
                require(self.identifier is None or identifier == self.identifier)
                if self.kind == "container":
                    docker("rm", "--force", "--volumes", identifier, timeout=remaining(deadline, 3))
                else:
                    docker("image", "rm", "--no-prune", identifier, timeout=remaining(deadline, 3))
                require(not self.inventory(deadline))
                return
            if self.identifier is not None or time.monotonic() >= settling:
                return
            time.sleep(remaining(deadline, 0.2))

    def __exit__(self, exc_type, failure, traceback):
        previous = signal.pthread_sigmask(signal.SIG_BLOCK, SIGNALS)
        try:
            self.cleanup()
        except Exception as cleanup:
            print(f"Disposable {self.kind} cleanup failed", file=sys.stderr)
            if failure is not None:
                raise BaseExceptionGroup("Verification and cleanup failed", [failure, cleanup]) from None
            raise
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, previous)


def prepare(directory):
    manifest = Path("linux/Cargo.toml").resolve()
    candidates = []
    with (directory / "tests.jsonl").open() as records:
        for line in records:
            event = json.loads(line)
            if (event["reason"] == "compiler-artifact" and event["profile"]["test"]
                    and event["manifest_path"] == str(manifest)
                    and event["target"]["name"] == "real-coffee-linux"
                    and event["target"]["kind"] == ["bin"]
                    and event["features"] == ["disposable"]):
                candidates.append(event["executable"])
    binary, = candidates
    target = directory / "target/debug"
    fixture = directory / "fixture"
    fixture.mkdir()
    require(isinstance(binary, str) and target.resolve(strict=True) == target)
    for source, name in ((Path(binary), "tests"), (target / "real-coffee-linux", "app")):
        require(source.is_relative_to(target) and source.resolve(strict=True) == source)
        require(source.is_file() and os.access(source, os.X_OK))
        require(not source.is_symlink() and not any(parent.is_symlink() for parent in source.parents))
        shutil.copyfile(source, fixture / name)
        (fixture / name).chmod(0o555)
    (fixture / "client.py").write_bytes(Path("linux/fixture_client.py").read_bytes())
    (fixture / "client.py").chmod(0o444)
    fixture.chmod(0o755)
    return fixture


def create(stack, flags, image, command, *, cancel=False):
    resource = stack.enter_context(Resource("container"))
    identifier = docker(
        "create", "--pull=never", "--log-driver=none", "--no-healthcheck",
        "--init=false", "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges",
        "--user=10001:10001", "--label", resource.label, "--ulimit", "core=0:0",
        "--tmpfs", "/tmp:rw,nosuid,nodev,noexec,mode=1777", *flags,
        "--entrypoint", "/usr/bin/env", image, "-i", "PATH=/usr/bin:/bin", *command,
    )
    if cancel:
        require(resource.inventory(None) == {identifier})
        raise CancelledCreate(resource)
    return resource.claim(identifier)


def state(identifier):
    return docker("inspect", "--type=container", "--format",
                  "{{.State.Status}} {{.State.ExitCode}}", identifier)


def start_server(stack):
    server = create(
        stack, ["--network=none", "--tmpfs", "/data:rw,nosuid,nodev,noexec,uid=10001,gid=10001,mode=0700"],
        IMAGE,
        ["HOME=/data", "DATA_FOLDER=/data", "DOMAIN=http://127.0.0.1:18175",
         "ROCKET_ADDRESS=127.0.0.1", "ROCKET_PORT=18175", "WEB_VAULT_ENABLED=false",
         "ENABLE_WEBSOCKET=false", "DISABLE_ICON_DOWNLOAD=true", "SIGNUPS_ALLOWED=true",
         "/vaultwarden"],
    )
    require(docker("start", server) == server)
    require(docker("inspect", "--format", "{{.HostConfig.NetworkMode}}", server) == "none")
    require(state(server) == "running 0")
    return server


def interrupt_server(server, client):
    require(docker("start", client) == client)
    until = time.monotonic() + 55
    while time.monotonic() < until:
        require(state(client) == "running 0" and state(server) == "running 0")
        marker = subprocess.run(
            ["docker", "exec", client, "/usr/bin/test", "-f", "/tmp/ready"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5,
        )
        if marker.returncode == 0:
            require(docker("kill", server) == server)
            require(docker("wait", client, timeout=15) == "137")
            print("Server exit terminated the bound client")
            return
        time.sleep(0.25)
    raise TimeoutError


def report_client_failure(result):
    diagnostics = result.stderr.splitlines()
    reasons = [failure.value for failure in Failure if failure.value.encode() in diagnostics]
    if reasons:
        for reason in reasons:
            print(reason)
    elif result.returncode:
        print("Disposable client exited without a test diagnostic")
    else:
        print(Failure.EVIDENCE.value)


def verify_client(client, mode):
    try:
        result = subprocess.run(
            ["docker", "start", "--attach", client], stdin=subprocess.DEVNULL,
            capture_output=True, timeout=360,
        )
    except subprocess.TimeoutExpired:
        print("Disposable client timed out")
        raise
    lines = result.stdout.decode(errors="replace").splitlines()
    expected = []
    if mode == "foreign":
        expected.append("Foreign listener untouched")
    else:
        expected.append("Disabled session and ambient proxies rejected")
        for name, stages in TESTS.items():
            if name == "stale_gtk_replies":
                expected.append("Private Weston desktop shell ready")
            expected.append(f"{name} private display and bus ready")
            expected.extend(stage_outcome(name, stage) for stage in stages)
            expected.append(f"{name} private display responded after client exit")
            expected.append(f"{name} passed")
        expected.append("Fixture compositor stopped")
    if result.returncode or lines != expected:
        report_client_failure(result)
    for line in expected:
        if lines.count(line) != 1:
            print(f"Missing outcome: {line}")
            raise RuntimeError
        print(line)
    require(lines == expected and result.returncode == 0 and state(client) == "exited 0")


def exercise(image, fixture, mode):
    with ExitStack() as stack:
        server = None if mode == "foreign" else start_server(stack)
        flags = ["--mount", f"type=bind,src={fixture},dst=/fixture,readonly"]
        if server:
            flags.extend([f"--network=container:{server}", f"--pid=container:{server}"])
        else:
            flags.append("--network=none")
        client = create(
            stack, flags, image,
            ["HOME=/tmp/home", "XDG_RUNTIME_DIR=/tmp/runtime", "GDK_BACKEND=wayland", "GTK_A11Y=none",
             "GSK_RENDERER=cairo", "GSETTINGS_BACKEND=memory", "RC_LINUX_DISPOSABLE=1",
             "LANG=C.UTF-8", "dbus-run-session", "--", "python3", "-Bu", "/fixture/client.py", mode],
            cancel=mode == "cancel",
        )
        if server:
            joined = docker("inspect", "--format",
                            "{{.HostConfig.NetworkMode}} {{.HostConfig.PidMode}}", client)
            require(joined == f"container:{server} container:{server}")
        if mode == "interrupt":
            interrupt_server(server, client)
        else:
            verify_client(client, mode)
            if server:
                require(state(server) == "running 0")


def main():
    require(sys.platform == "linux" and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted")
    require(os.environ.get("GITHUB_ACTIONS") == "true" and os.environ.get("GITHUB_JOB") == "wayland")
    require(os.environ.get("GITHUB_REPOSITORY") == "nervouna/real-coffee")
    root = Path(os.environ["CARGO_TARGET_DIR"]).parent
    require(root.parent == Path(os.environ["RUNNER_TEMP"]) and not root.is_symlink())
    require(re.fullmatch(r"rc-linux\.[a-zA-Z0-9]{8}", root.name) and not root.stat().st_mode & 0o077)
    for sig in SIGNALS:
        signal.signal(sig, interrupted)
    fixture = prepare(root)
    docker("pull", IMAGE, timeout=180)
    print("Pinned server image ready")
    print("Building disposable GTK runtime")
    with Resource("image") as runtime:
        with Path("linux/fixture.Dockerfile").open("rb") as recipe:
            subprocess.run(
                ["docker", "build", "--pull", "--label", runtime.label, "--iidfile", str(root / "image"), "-"],
                stdin=recipe, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, timeout=240,
            )
        image = runtime.claim((root / "image").read_text().strip())
        for mode in ("foreign", "cancel", "interrupt", "exercise"):
            print(f"Checking disposable {mode}", flush=True)
            try:
                exercise(image, fixture, mode)
            except CancelledCreate as failure:
                require(mode == "cancel" and not failure.resource.inventory(None))
                print("Recovered unacknowledged container creation")
            else:
                require(mode != "cancel")
            print(f"Disposable {mode} teardown verified")
    print("Disposable runtime image removed")


if __name__ == "__main__":
    try:
        main()
    except (BaseExceptionGroup, OSError, ValueError, RuntimeError, KeyError, subprocess.SubprocessError):
        sys.exit("Disposable Linux verification failed")
