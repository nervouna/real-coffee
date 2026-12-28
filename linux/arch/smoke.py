import json
import os
import subprocess
import time
from pathlib import Path

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, GLib

BINARY = Path("/usr/bin/real-coffee-prototype")
DESKTOP = "/usr/share/applications/io.damao.realcoffee.desktop"
SWAY = Path("/opt/check/sway")


def wait_for(check):
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        GLib.MainContext.default().iteration(False)
        result = check()
        if result:
            return result
        time.sleep(0.1)
    raise TimeoutError


def sockets(sway):
    if sway.poll() is not None:
        raise ChildProcessError
    runtime = Path(os.environ["XDG_RUNTIME_DIR"])
    for pattern, variable in (("wayland-*", "WAYLAND_DISPLAY"), ("sway-ipc.*.sock", "SWAYSOCK")):
        matches = [path for path in runtime.glob(pattern) if path.is_socket() and not path.is_symlink()]
        if not matches:
            return False
        path, = matches
        os.environ[variable] = str(path)
    return True


def verify_compositor(sway):
    process = Path("/proc") / str(sway.pid)
    if (process / "exe").resolve(strict=True) != SWAY:
        raise RuntimeError
    lines = (process / "status").read_text().splitlines()
    status = dict(line.split(":", 1) for line in lines if ":" in line)
    if status["Uid"].split() != ["10002"] * 4 or status["NoNewPrivs"].strip() != "1":
        raise PermissionError
    if any(int(status[key], 16) for key in ("CapInh", "CapPrm", "CapEff", "CapAmb")):
        raise PermissionError


def window():
    tree = subprocess.check_output(["swaymsg", "-r", "-t", "get_tree"], timeout=3)
    nodes = [json.loads(tree)]
    while nodes:
        node = nodes.pop()
        nodes.extend(node["nodes"])
        nodes.extend(node["floating_nodes"])
        if node.get("shell") == "xdg_shell" and node.get("app_id") == "io.damao.realcoffee" and node["visible"]:
            process = Path("/proc") / str(node["pid"])
            if (process / "exe").resolve(strict=True) != BINARY:
                raise RuntimeError
            if (process / "cmdline").read_bytes().split(b"\0") != [bytes(BINARY), b""]:
                raise RuntimeError
            return process
    return None


def children(node):
    for index in range(node.get_child_count()):
        child = node.get_child_at_index(index)
        if child is not None:
            yield child


def signed_out(process):
    desktop = Atspi.get_desktop(0)
    if desktop is None:
        return False
    nodes = [app for app in children(desktop) if app.get_process_id() == int(process.name)]
    while nodes:
        node = nodes.pop()
        if node.get_name() == "Signed out" and node.get_state_set().contains(Atspi.StateType.VISIBLE):
            return True
        nodes.extend(children(node))
    return False


def main():
    if os.getuid() != 10002 or not Path("/.dockerenv").is_file() or not os.environ["DBUS_SESSION_BUS_ADDRESS"]:
        raise RuntimeError
    if any(key in os.environ for key in ("DISPLAY", "WAYLAND_DISPLAY", "WAYLAND_SOCKET", "SWAYSOCK")):
        raise RuntimeError
    for args, code in ((["--disposable-login"], 64), ([], 69)):
        if subprocess.run([BINARY, *args], capture_output=True, timeout=5).returncode != code:
            raise RuntimeError
    config = Path(os.environ["XDG_RUNTIME_DIR"]) / "sway.conf"
    config.write_text("xwayland disable\n")
    with subprocess.Popen([SWAY, "-c", config], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as sway:
        try:
            wait_for(lambda: sockets(sway))
            verify_compositor(sway)
            Atspi.init()
            subprocess.run(["gio", "launch", DESKTOP], check=True, timeout=5, stdout=subprocess.DEVNULL)
            process = wait_for(window)
            wait_for(lambda: signed_out(process))
            subprocess.run(["swaymsg", f"[pid={process.name}] kill"], check=True, timeout=3, capture_output=True)
            wait_for(lambda: not process.exists())
        finally:
            sway.terminate()
            try:
                status = sway.wait(timeout=5)
            except subprocess.TimeoutExpired:
                sway.kill()
                raise
            if status not in (0, -15):
                raise RuntimeError
    print("Signed-out window verified")


if __name__ == "__main__":
    main()
