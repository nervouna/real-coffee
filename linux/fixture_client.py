import os
import re
import select
import socket
import subprocess
import sys
import time
from enum import Enum
from pathlib import Path

TESTS = {
    "identity_requires_owner_and_private_loopback": (),
    "protected_logins_are_unavailable": (),
    "stale_gtk_replies": (
        "lock-rejects-late-replies",
        "sign-out-and-sign-in-reject-late-replies",
        "replacement-rejects-late-replies",
        "close-rejects-late-replies",
        "suspend-rejects-late-replies",
    ),
    "wayland_login_round_trip": (
        "round-trip-runtime", "server-binding", "registration", "observer-ready",
        "login-window-mapped", "wrong-password-settled",
        "wrong-password", "sign-in-and-sync", "invalid-draft", "create", "search", "edit-and-sync",
        "independent-readback", "unknown-fields", "lock", "password-unlock",
        "same-account-sign-in", "reject-stale-write", "account-replacement",
        "failed-sign-in-rolled-back", "failed-unlock-relocked-and-retried",
        "cancelled-preflight-did-not-write", "protected-edit-rejected", "simulated-suspend", "sign-out",
    ),
    "fresh_process_is_signed_out": ("restart",),
}


class Failure(Enum):
    SERVER = "Disposable server readiness timed out"
    TIMEOUT = "Disposable command timed out"
    INTERRUPTED = "Disposable test was interrupted"
    UI = "Disposable UI did not settle"
    PANIC = "Disposable test panicked"
    EXIT = "Disposable test exited unsuccessfully"
    EVIDENCE = "Disposable test evidence missing or inconsistent"


def require(valid):
    if not valid:
        raise RuntimeError("Missing fixture evidence")


def launch_status(**settings):
    process = subprocess.run(
        ["/fixture/app", "--disposable-login"], stdin=subprocess.DEVNULL,
        capture_output=True, timeout=10, env={**os.environ, **settings},
    )
    if process.returncode == 77:
        require(not process.stdout and not process.stderr)
    return process.returncode


def foreign_listener():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 18175))
        listener.listen()
        require(launch_status() == 77)
        require(not select.select([listener], [], [], 0)[0])
        require(listener.getsockopt(socket.SOL_SOCKET, socket.SO_ACCEPTCONN))
    print("Foreign listener untouched")


def failure_kind(result):
    if result.returncode == 0:
        return Failure.EVIDENCE
    if result.returncode < 0:
        return Failure.INTERRUPTED
    if b'Error: "Widget did not settle"' in result.stderr.splitlines():
        return Failure.UI
    if b"panicked at" in result.stderr:
        return Failure.PANIC
    return Failure.EXIT


def check_result(case, stages, result):
    evidence = result.stderr.decode(errors="replace").splitlines()
    outcomes = [line for line in evidence if line.startswith("Fixture ")]
    for index, stage in enumerate(stages):
        require(index < len(outcomes) and outcomes[index] == f"Fixture {stage} passed")
        print(f"{stage} passed")
    require(len(outcomes) == len(stages))
    stdout = result.stdout.decode(errors="replace").splitlines()
    passed = f"test {case} ... ok"
    require(result.returncode == 0 and stdout.count(passed) == 1)
    summary = r"test result: ok\. 1 passed; 0 failed; 0 ignored; 0 measured; \d+ filtered out; finished in [0-9.]+s"
    require(sum(bool(re.fullmatch(summary, line)) for line in stdout) == 1)


def test_case(name, stages):
    case = f"disposable::widgets::tests::{name}"
    result = subprocess.run(
        ["/fixture/tests", "--exact", case, "--test-threads=1", "--nocapture"],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=180,
    )
    try:
        check_result(case, stages, result)
    except RuntimeError:
        print(failure_kind(result).value, file=sys.stderr)
        raise
    print(f"{name} passed")


def interrupt_fixture():
    with subprocess.Popen(
        ["/fixture/app", "--disposable-login"], stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as client:
        try:
            time.sleep(0.5)
            require(client.poll() is None)
            Path("/tmp/ready").touch()
            client.wait(timeout=75)
            raise RuntimeError("Client exited first")
        finally:
            if client.poll() is None:
                client.kill()


def run(mode):
    os.umask(0o077)
    root = Path("/tmp/runtime")
    root.mkdir(mode=0o700, exist_ok=True)
    Path("/tmp/home").mkdir(mode=0o700, exist_ok=True)
    if mode == "foreign":
        foreign_listener()
        return

    deadline = time.monotonic() + 45
    while not any(line.split()[1:4] == ["0100007F:46FF", "00000000:0000", "0A"]
                  for line in Path("/proc/net/tcp").read_text().splitlines()):
        if time.monotonic() >= deadline:
            print(Failure.SERVER.value, file=sys.stderr)
            raise TimeoutError("Private server unavailable")
        time.sleep(0.2)
    require(launch_status(RC_LINUX_DISPOSABLE="0") == 77)
    require(launch_status(HTTP_PROXY="http://127.0.0.1:18176") == 77)
    require(launch_status() == 69)
    print("Disabled session and ambient proxies rejected")
    require(mode in ("exercise", "interrupt"))
    with subprocess.Popen(
        ["weston", "--backend=headless", "--renderer=pixman", "--shell=kiosk-shell.so",
         "--no-config", "--socket=wayland-1", "--idle-time=0"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as compositor:
        try:
            deadline = time.monotonic() + 10
            while not (root / "wayland-1").is_socket():
                require(compositor.poll() is None and time.monotonic() < deadline)
                time.sleep(0.05)
            os.environ["WAYLAND_DISPLAY"] = "wayland-1"
            if mode == "interrupt":
                interrupt_fixture()
            for name, stages in TESTS.items():
                test_case(name, stages)
                require(compositor.poll() is None)
        finally:
            compositor.terminate()
            try:
                status = compositor.wait(timeout=5)
            except subprocess.TimeoutExpired:
                compositor.kill()
                raise
            require(status in (0, -15))
    print("Fixture compositor stopped")


if __name__ == "__main__":
    try:
        run(sys.argv[1])
    except subprocess.TimeoutExpired:
        sys.exit(Failure.TIMEOUT.value)
    except (OSError, RuntimeError, subprocess.SubprocessError):
        sys.exit(1)
