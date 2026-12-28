import os
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import contextmanager
from enum import Enum
from pathlib import Path

GTK_STARTUP = ("gtk-test-entered", "wayland-initialized", "application-created", "application-registered")

TESTS = {
    "identity_requires_owner_and_private_loopback": (),
    "protected_logins_are_unavailable": (),
    "stale_gtk_replies": (
        *GTK_STARTUP,
        "lock-rejects-late-replies",
        "sign-out-and-sign-in-reject-late-replies",
        "replacement-rejects-late-replies",
        "close-rejects-late-replies",
        "suspend-rejects-late-replies",
    ),
    "wayland_login_round_trip": (
        *GTK_STARTUP,
        "round-trip-runtime", "server-binding", "registration", "observer-ready",
        "login-window-mapped", "wrong-password-settled",
        "wrong-password", "sign-in-and-sync", "invalid-draft", "create", "search", "edit-and-sync",
        "independent-readback", "unknown-fields", "lock", "password-unlock",
        "same-account-sign-in", "reject-stale-write", "account-replacement",
        "failed-sign-in-rolled-back", "failed-unlock-relocked-and-retried",
        "cancelled-preflight-did-not-write", "protected-edit-rejected", "simulated-suspend", "sign-out",
    ),
    "fresh_process_is_signed_out": (*GTK_STARTUP, "restart"),
}


def stage_outcome(name, stage):
    if stage in GTK_STARTUP:
        return f"{name} {stage} passed"
    return f"{stage} passed"


class Failure(Enum):
    SERVER = "Disposable server readiness timed out"
    BUS = "Private session bus unavailable"
    DISPLAY = "Private Weston display unavailable"
    DISPLAY_SHELL = "Private Weston shell did not match the selected mode"
    DISPLAY_PROBE = "Private Weston failed the post-client display check"
    DISPLAY_EXIT = "Private Weston exited before shutdown"
    DISPLAY_SIGNAL = "Private Weston was terminated by a signal before shutdown"
    DISPLAY_ABORT = "Private Weston received SIGABRT before shutdown"
    DISPLAY_FAULT = "Private Weston received SIGSEGV before shutdown"
    DISPLAY_KILL = "Private Weston received SIGKILL before shutdown"
    DISPLAY_STOP = "Private Weston shutdown failed"
    DISPLAY_STOP_SIGNAL = "Private Weston received an unexpected signal during shutdown"
    DISPLAY_STOP_TIMEOUT = "Private Weston shutdown timed out"
    TIMEOUT = "Disposable command timed out"
    INTERRUPTED = "Disposable test was interrupted"
    WAYLAND = "Disposable GTK Wayland initialization failed"
    SURFACE = "Disposable GTK window surface unavailable"
    FRAME = "Disposable GTK frame did not complete"
    CLOSE = "Disposable GTK window surface did not close"
    REGISTRATION = "Disposable GTK application registration failed"
    RUNTIME = "Disposable runtime initialization failed"
    RUST = "Disposable Rust test returned another named error"
    UI = "Disposable UI did not settle"
    PANIC = "Disposable test panicked"
    EXIT = "Disposable test exited unsuccessfully"
    EVIDENCE = "Disposable test evidence missing or inconsistent"


def require(valid, failure=None):
    if not valid:
        if failure is not None:
            print(failure.value, file=sys.stderr)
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
    errors = {
        b'Error: "Wayland startup failed"': Failure.WAYLAND,
        b'Error: "Window surface unavailable"': Failure.SURFACE,
        b'Error: "Window frame did not complete"': Failure.FRAME,
        b'Error: "Window surface did not close"': Failure.CLOSE,
        b'Error: "GTK unavailable"': Failure.REGISTRATION,
        b'Error: "Runtime unavailable"': Failure.RUNTIME,
        b'Error: "Widget did not settle"': Failure.UI,
        b'Error: "Evidence unavailable"': Failure.EVIDENCE,
    }
    for line in result.stderr.splitlines():
        if line.startswith(b'Error: "') and line.endswith(b'"'):
            return errors.get(line, Failure.RUST)
    if b"panicked at" in result.stderr:
        return Failure.PANIC
    return Failure.EXIT


def check_result(name, case, stages, result):
    evidence = result.stderr.decode(errors="replace").splitlines()
    outcomes = [line for line in evidence if line.startswith("Fixture ")]
    for index, stage in enumerate(stages):
        require(index < len(outcomes) and outcomes[index] == f"Fixture {stage} passed")
        print(stage_outcome(name, stage))
    require(len(outcomes) == len(stages))
    stdout = result.stdout.decode(errors="replace").splitlines()
    passed = f"test {case} ... ok"
    require(result.returncode == 0 and stdout.count(passed) == 1)
    summary = r"test result: ok\. 1 passed; 0 failed; 0 ignored; 0 measured; \d+ filtered out; finished in [0-9.]+s"
    require(sum(bool(re.fullmatch(summary, line)) for line in stdout) == 1)


def test_case(name, stages, environment, *, desktop):
    case = f"disposable::widgets::tests::{name}"
    result = subprocess.run(
        ["/fixture/tests", "--exact", case, "--test-threads=1", "--nocapture"],
        stdin=subprocess.DEVNULL, capture_output=True, timeout=180, env=environment,
    )
    try:
        check_result(name, case, stages, result)
    except RuntimeError:
        print(failure_kind(result).value, file=sys.stderr)
        raise
    finally:
        check_display(environment, time.monotonic() + 10, Failure.DISPLAY_PROBE, desktop=desktop)
        print(f"{name} private display responded after client exit")


def interrupt_fixture(environment):
    with subprocess.Popen(
        ["/fixture/app", "--disposable-login"], stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=environment,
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


def early_display_exit(status):
    if status >= 0:
        return Failure.DISPLAY_EXIT
    return {
        signal.SIGABRT: Failure.DISPLAY_ABORT,
        signal.SIGSEGV: Failure.DISPLAY_FAULT,
        signal.SIGKILL: Failure.DISPLAY_KILL,
    }.get(-status, Failure.DISPLAY_SIGNAL)


def stop_service(child, failure):
    status = child.poll()
    if status is not None:
        if failure is Failure.DISPLAY:
            failure = early_display_exit(status)
        print(failure.value, file=sys.stderr)
        raise RuntimeError("Private service exited before shutdown")
    try:
        child.terminate()
        status = child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        if failure is Failure.DISPLAY:
            failure = Failure.DISPLAY_STOP_TIMEOUT
        print(failure.value, file=sys.stderr)
        child.kill()
        raise
    if failure is Failure.DISPLAY:
        failure = Failure.DISPLAY_STOP_SIGNAL if status < 0 else Failure.DISPLAY_STOP
    require(status in (0, -signal.SIGTERM), failure)


@contextmanager
def service(command, address, environment, deadline, failure):
    try:
        child = subprocess.Popen(
            command, env=environment, stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
    except OSError:
        print(failure.value, file=sys.stderr)
        raise
    with child:
        try:
            while not address.is_socket():
                require(child.poll() is None and time.monotonic() < deadline, failure)
                time.sleep(0.05)
            require(not address.is_symlink() and child.poll() is None, failure)
            yield
        finally:
            stop_service(child, failure)


def probe(command, environment, deadline, failure):
    remaining = deadline - time.monotonic()
    require(remaining > 0, failure)
    try:
        result = subprocess.run(
            command, env=environment, stdin=subprocess.DEVNULL, capture_output=True, timeout=remaining,
        )
    except (OSError, subprocess.TimeoutExpired):
        print(failure.value, file=sys.stderr)
        raise
    require(result.returncode == 0, failure)
    return result.stdout


def check_display(environment, deadline, failure, *, desktop):
    address = Path(environment["XDG_RUNTIME_DIR"]) / environment["WAYLAND_DISPLAY"]
    require(address.is_socket() and not address.is_symlink(), failure)
    protocols = probe(["wayland-info"], environment, deadline, failure)
    for protocol in (b"wl_compositor", b"wl_output", b"xdg_wm_base"):
        require(protocol in protocols, failure)
    desktop_advertised = b"weston_desktop_shell" in protocols
    require(desktop_advertised == desktop, Failure.DISPLAY_SHELL)


@contextmanager
def private_desktop(root, *, desktop=False):
    with tempfile.TemporaryDirectory(dir=root) as directory:
        bus = Path(directory) / "bus"
        socket_path = Path(directory) / "wayland-1"
        address = f"unix:path={bus}"
        environment = {**os.environ, "XDG_RUNTIME_DIR": directory, "DBUS_SESSION_BUS_ADDRESS": address}
        daemon = ["dbus-daemon", "--session", "--nofork", "--nopidfile", f"--address={address}"]
        shell = "desktop-shell.so" if desktop else "kiosk-shell.so"
        weston = ["weston", "--backend=headless", "--renderer=pixman", f"--shell={shell}",
                  "--no-config", "--socket=wayland-1", "--idle-time=0"]
        deadline = time.monotonic() + 10
        with service(daemon, bus, environment, deadline, Failure.BUS):
            probe(
                ["dbus-send", "--session", "--print-reply=literal", "--dest=org.freedesktop.DBus",
                 "/org/freedesktop/DBus", "org.freedesktop.DBus.Peer.Ping"],
                environment, deadline, Failure.BUS,
            )
            with service(weston, socket_path, environment, deadline, Failure.DISPLAY):
                environment["WAYLAND_DISPLAY"] = socket_path.name
                check_display(environment, deadline, Failure.DISPLAY, desktop=desktop)
                if desktop:
                    print("Private Weston desktop shell ready")
                yield environment
    require(not Path(directory).exists())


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
    if mode == "interrupt":
        with private_desktop(root) as environment:
            interrupt_fixture(environment)
    for name, stages in TESTS.items():
        desktop = name == "stale_gtk_replies"
        with private_desktop(root, desktop=desktop) as environment:
            print(f"{name} private display and bus ready")
            test_case(name, stages, environment, desktop=desktop)
        print(f"{name} passed")
    print("Fixture compositor stopped")


if __name__ == "__main__":
    try:
        run(sys.argv[1])
    except subprocess.TimeoutExpired:
        sys.exit(Failure.TIMEOUT.value)
    except (OSError, RuntimeError, subprocess.SubprocessError):
        sys.exit(1)
