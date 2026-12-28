import os
import re
import socket
import subprocess
import sys
import time
from contextlib import contextmanager
from pathlib import Path

from verify_apk import APP, PACKAGE, TEST


SERIAL = "emulator-5554"
CLASS = f"{PACKAGE}.AndroidSmokeTest"
CASES = ("loadsAndroidCore", "searchesLoginSummaries", "freshProcessStartsSignedOut")


def verify_case(case, report, previous):
    def values(key):
        return re.findall(rf"^INSTRUMENTATION_STATUS: {key}=(.*)$", report, re.M)

    if any(marker in report for marker in ("INSTRUMENTATION_FAILED", "INSTRUMENTATION_ABORTED", "FAILURES!!!")):
        raise ValueError(f"Instrumentation failed for {case}")
    if re.findall(r"^INSTRUMENTATION_STATUS_CODE: (.*)$", report, re.M) != ["1", "42", "0"]:
        raise ValueError(f"{case} failed, skipped or did not finish")
    for key, expected in (("class", CLASS), ("test", case), ("numtests", "1"), ("current", "1")):
        if values(key) != [expected, expected]:
            raise ValueError(f"Unexpected {key} for {case}")
    if re.findall(r"^INSTRUMENTATION_CODE: (.*)$", report, re.M) != ["-1"]:
        raise ValueError(f"Wrong instrumentation result for {case}")
    if not report.strip().endswith("INSTRUMENTATION_CODE: -1") or "OK (1 test)" not in report.splitlines():
        raise ValueError(f"No successful JUnit result for {case}")
    pids = values("completed_pid")
    if len(pids) != 1 or not pids[0].isdigit() or int(pids[0]) <= 1 or int(pids[0]) in previous:
        raise ValueError(f"Missing or reused process for {case}")
    return int(pids[0])


def adb(*args, timeout=15):
    executable = Path(os.environ["ANDROID_HOME"]) / "platform-tools/adb"
    result = subprocess.run([executable, *args], timeout=timeout, capture_output=True, text=True, check=True)
    return result.stdout.strip()


def target(*args, timeout=15):
    return adb("-s", SERIAL, *args, timeout=timeout)


def ready(listing, *, booting=False):
    lines = listing.splitlines()
    if not lines or lines[0] != "List of devices attached":
        raise RuntimeError("Unexpected ADB inventory")
    if not lines[1:] or lines[1:] == [f"{SERIAL}\toffline"]:
        return False
    if booting and len(lines) == 2 and lines[1] in {f"{SERIAL}\tconnecting", f"{SERIAL}\tauthorizing"}:
        return False
    if lines[1:] != [f"{SERIAL}\tdevice"]:
        raise RuntimeError("Foreign or shared ADB target")
    return True


def wait_for_boot(process, name):
    deadline = time.monotonic() + 300
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("Emulator exited during startup")
        if ready(adb("devices"), booting=True) and target("shell", "getprop", "sys.boot_completed") == "1":
            if target("emu", "avd", "name").splitlines() != [name, "OK"]:
                raise RuntimeError("Unexpected AVD")
            if target("shell", "getprop", "ro.product.cpu.abi") != "x86_64":
                raise RuntimeError("Unexpected emulator ABI")
            if target("shell", "getprop", "ro.build.version.sdk") != "35":
                raise RuntimeError("Unexpected emulator SDK")
            return
        time.sleep(2)
    raise TimeoutError("Emulator did not boot in 300 seconds")


@contextmanager
def running(command):
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        yield process
    finally:
        process.terminate()
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=10)


def exercise(process):
    target("shell", "wm", "dismiss-keyguard")
    for apk in (APP, TEST):
        result = target("install", "-t", apk, timeout=90)
        if result.splitlines()[-1:] != ["Success"]:
            raise RuntimeError(f"Installation failed for {apk.name}")
    previous = set()
    for case in CASES:
        if process.poll() is not None or not ready(adb("devices")):
            raise RuntimeError("Lost the disposable emulator")
        target("shell", "am", "force-stop", PACKAGE)
        print(f"Running {case}", flush=True)
        report = target(
            "shell", "am", "instrument", "-w", "-r",
            "-e", "class", f"{CLASS}#{case}",
            f"{PACKAGE}.test/androidx.test.runner.AndroidJUnitRunner",
            timeout=120,
        )
        previous.add(verify_case(case, report, previous))
        print(f"{case} passed in a fresh process, 0 skipped", flush=True)


def run(name):
    if os.getpid() != 1 or os.geteuid() == 0 or socket.if_nameindex() != [(1, "lo")]:
        raise RuntimeError("Expected an unprivileged isolated PID and network namespace")
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        raise RuntimeError("KVM unavailable")
    executable = Path(os.environ["ANDROID_HOME"]) / "emulator/emulator"
    if adb("devices") != "List of devices attached":
        raise RuntimeError("Expected an empty ADB namespace")
    command = [
        executable, "-avd", name, "-port", "5554", "-no-window", "-no-audio",
        "-no-boot-anim", "-no-snapshot", "-gpu", "swiftshader", "-accel", "on",
        "-cores", "2", "-memory", "2048",
    ]
    with running(command) as process:
        wait_for_boot(process, name)
        print("Verified isolated API 35 x86_64 emulator with KVM", flush=True)
        exercise(process)


if __name__ == "__main__":
    run(sys.argv[1])
