import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, suppress
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from select import select
from threading import Event
from typing import NamedTuple, Optional
from uuid import UUID

DERIVED_DATA = Path("build/DerivedData/RealCoffee")
BOOT_TIMEOUT = 180
IDENTITY_TIMEOUT = 30
SYSTEM_APP = re.compile(
    rb"^(?:\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}\] )?"
    rb"Status=4, isTerminal=NO, Elapsed=\d\d:[0-5]\d\.?\r?\n",
    re.MULTILINE,
)
UI = "RealCoffeeiOSUITests"
FILTER_ERROR = re.compile(
    rb"^(?:[^:\r\n]*/)?iOSFilterBarEdgeTests\.swift:([1-9][0-9]{0,4}):(?:[0-9]+:)? error: "
    rb"(?:-\[(?:RealCoffeeiOSUITests\.)?iOSFilterBarEdgeTests (\w+)\]"
    rb"|(?:RealCoffeeiOSUITests\.)?iOSFilterBarEdgeTests\.(\w+)\(\))",
    re.MULTILINE,
)
GENERATOR = "iOSGeneratorStableLayoutTests"
LENGTH_CASE = f"{GENERATOR}/testLengthSectionStaysPutFromTheShortestToTheLongestPassword()"
PASSPHRASE_CASE = f"{GENERATOR}/testPassphraseControlsStayPutAcrossRegenerations()"
SLIDER_CASE = f"{GENERATOR}/testSliderPositionHoldsWhileTheSliderIsDragged()"
REQUIRED = {LENGTH_CASE, PASSPHRASE_CASE, SLIDER_CASE}
PHASES = {
    LENGTH_CASE: (
        "length",
        rb"controls|minimum|capture-8|maximum|press|measure|correct|capture-128|regenerate-(?:[1-9]|1[0-9]|20)|complete",
    ),
    PASSPHRASE_CASE: ("passphrase", rb"controls|regenerate-(?:[1-9]|1[0-9]|20)|complete"),
    SLIDER_CASE: ("slider", rb"controls|drag-[048]|complete"),
}


def expected_cases():
    cases = set()
    for path in Path("apple", UI).rglob("*.swift"):
        suite = None
        for line in path.read_text().splitlines():
            declaration = re.search(r"\b(?:class|extension)\s+(\w+)", line)
            if declaration:
                suite = declaration[1]
            method = re.search(r"\bfunc\s+(test\w*)\s*\(", line)
            if method:
                cases.add(f"{suite}/{method[1]}()")
    if not REQUIRED <= cases:
        sys.exit("Missing required generator cases")
    return cases


def walk(nodes):
    for node in nodes:
        yield node
        yield from walk(node.get("children", []))


def failure(case):
    details = " ".join(node["name"] for node in walk([case]) if node["nodeType"] == "Failure Message")
    if re.search(r"timeout|timed out|execution time allowance|time limit exceeded", details, re.I):
        return " timeout"
    if re.search(r"XCTAssert|XCTFail|assertion failed", details, re.I):
        return " assertion"
    return ""


def test_activities(result, case):
    return subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "activities", "--path", result, "--test-id", case],
        stderr=subprocess.PIPE,
    )


def report_phases(activities, output, case):
    name, phases = PHASES[case]
    prefix = f"Generator {name} ".encode("ascii")
    totals = rb"(?: taps ([0-9]{1,6})ms snapshots ([0-9]{1,6})ms\b)?"
    pattern = re.compile(prefix + rb"(" + phases + rb") ([0-9]{1,6})ms\b" + totals)
    checkpoints = set(pattern.findall(output))
    checkpoints.update(pattern.findall(activities))
    if not checkpoints:
        print(f"No {name} phase timing recorded")
    for phase, elapsed, taps, snapshots in sorted(checkpoints, key=lambda item: int(item[1])):
        line = f"{name.title()} phase {phase.decode('ascii')} at {int(elapsed)}ms from setup"
        if taps:
            line += f", cumulative taps {int(taps)}ms and snapshots {int(snapshots)}ms"
        print(line)


def report_filter_locations(case, output):
    method = case.split("/", 1)[1].removesuffix("()").encode()
    locations = set()
    for line, objc, swift in FILTER_ERROR.findall(output):
        if method == (objc or swift):
            locations.add(int(line))
    if not locations:
        print("Filter diagnostic unavailable")
    for line in sorted(locations):
        print(f"Filter diagnostic at iOSFilterBarEdgeTests.swift:{line}")


def report(result, expected, primary, output):
    data = subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
        stderr=subprocess.PIPE,
    )
    nodes = json.loads(data)["testNodes"]
    targets = [UI]
    if primary:
        targets.extend(["RealCoffeeiOSTests", "RealCoffeeiOSAutoFillTests"])
    valid = True
    widths = set()
    if not primary and any(node["nodeType"] == "Unit test bundle" and node.get("children") for node in walk(nodes)):
        print("Unexpected secondary unit tests")
        valid = False
    for target in targets:
        bundles = [
            node for node in walk(nodes)
            if node["nodeType"] in ("Unit test bundle", "UI test bundle") and node["name"] == target
        ]
        cases = [node for node in walk(bundles) if node["nodeType"] == "Test Case"]
        passed = sum(case.get("result") == "Passed" for case in cases)
        print(f"{target} passed {passed}/{len(cases)}")
        if len(bundles) != 1 or not cases or passed != len(cases):
            valid = False
        if target != UI:
            continue
        if Counter(case["nodeIdentifier"] for case in cases) != Counter(expected):
            print("Incomplete or unexpected UI case inventory")
            valid = False
        for case in cases:
            name = case["nodeIdentifier"]
            if name not in expected:
                continue
            status = case.get("result")
            if status not in ("Passed", "Skipped", "Failed"):
                status = "Unknown"
            seconds = case.get("durationInSeconds")
            duration = f" {seconds:.3f}s" if isinstance(seconds, (float, int)) else ""
            reason = failure(case) if status == "Failed" else ""
            print(f"{name} {status}{duration}{reason}")
            if status == "Failed" and name.startswith("iOSFilterBarEdgeTests/"):
                report_filter_locations(name, output)
            if name not in REQUIRED:
                continue
            try:
                activities = test_activities(result, name)
            except (OSError, subprocess.SubprocessError):
                print(f"{name} activities unavailable")
                activities = b""
            if status == "Failed":
                report_phases(activities, output, name)
            measured = set(re.findall(rb"Generator width ([1-9]\d{2,3}) pt\b", activities))
            if len(measured) != 1:
                print(f"{name} missing or ambiguous generator width")
                valid = False
            widths.update(measured)
    if len(widths) != 1:
        print("Missing or inconsistent generator widths")
        return False, None
    width = int(widths.pop())
    print(f"Generator width {width} pt")
    return valid, width


def run(phone, expected, primary):
    if not phone:
        print("Missing required iPhone on the primary runtime")
        return 1, None
    command = [
        "xcodebuild", "test", "-project", "apple/RealCoffee.xcodeproj", "-scheme", "RealCoffeeiOS",
        "-destination", f"id={phone}", "-derivedDataPath", DERIVED_DATA,
        "-jobs", "2", "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
        "-default-test-execution-time-allowance", "60", "-maximum-test-execution-time-allowance", "180",
    ]
    if not primary:
        command.append(f"-only-testing:{UI}/{GENERATOR}")
    with tempfile.TemporaryDirectory() as directory:
        result = Path(directory) / "tests.xcresult"
        command.extend(["-resultBundlePath", result, "CODE_SIGNING_ALLOWED=NO"])
        process = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(f"xcodebuild exit {process.returncode}")
        if process.returncode:
            locations = re.findall(rb"iOSGeneratorStableLayoutTests\.swift:(\d{1,5}):(?:\d+:)? error:", process.stdout)
            for line in sorted(set(locations)):
                print(f"Generator diagnostic at {GENERATOR}.swift:{int(line)}")
        try:
            valid, width = report(result, expected, primary, process.stdout)
        except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError):
            print("Missing or invalid test evidence")
            return process.returncode or 1, None
        return process.returncode or int(not valid), width


def boot_phase(output):
    if not output:
        return "unavailable"
    _, marker, report = output.rpartition(b"Status=")
    if not marker:
        return "unknown"
    phases = {
        b"1": "backboard",
        b"2": "data migration",
        b"3": "data migration failed",
        b"4": "system app",
        b"4294967295": "finished",
    }
    return phases.get(report.partition(b",")[0], "unknown")


def check_migration(status):
    if b"Data Migration Failed" in status or re.search(rb"\bStatus=3,", status):
        print("iPhone migration failed")
        raise ValueError("Incomplete simulator boot")


class BootObserver:
    def __init__(self, *, allow_progress_trigger):
        self.allow_progress_trigger = allow_progress_trigger
        self.started = Event()
        self.signal = Event()
        self.process = None

    def completed(self, readiness):
        self.started.set()
        self.signal.set()

    def run(self, args, deadline, timeout):
        output = bytearray()
        with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0) as process:
            self.process = process
            try:
                self.started.set()
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining < 0 or not select([process.stdout], [], [], remaining)[0]:
                        raise subprocess.TimeoutExpired("bootstatus", timeout)
                    chunk = process.stdout.read(4096)
                    if not chunk:
                        break
                    output.extend(chunk)
                    check_migration(output)
                    if self.allow_progress_trigger and not self.signal.is_set() and SYSTEM_APP.search(output):
                        self.signal.set()
                code = process.wait(timeout=max(0, deadline - time.monotonic()))
            except subprocess.TimeoutExpired as error:
                error.output = bytes(output) or error.output
                raise
            finally:
                if process.poll() is None:
                    process.kill()
        result = subprocess.CompletedProcess(args, code, bytes(output))
        result.check_returncode()
        return result


def matches_identity(phone, output):
    expected = phone.encode("ascii")
    return output in (expected, expected + b"\n", expected + b"\r\n")


def identity_output(phone, output):
    if not output:
        return "no stdout observed"
    if matches_identity(phone, output):
        return "expected identity observed"
    return "other stdout observed"


class IdentityCommand(NamedTuple):
    env: dict[str, str]
    direct_path: Optional[str] = None


def selected_developer():
    xcode = Path(os.environ.get("IOS_XCODE_APP", ""))
    if not xcode.is_absolute():
        raise ValueError("Invalid selected Xcode")
    return (xcode / "Contents/Developer").resolve(strict=True)


def identity_environment(developer):
    inherited = ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE")
    env = {key: os.environ[key] for key in inherited if key in os.environ}
    env["DEVELOPER_DIR"] = str(developer)
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    return env


def find_primary_simctl():
    developer = selected_developer()
    output = subprocess.check_output(
        ["xcrun", "--find", "simctl"], stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30
    )
    path = output.decode("utf-8").removesuffix("\n")
    tool = Path(path)
    if not path.isprintable() or not tool.is_absolute() or tool.name != "simctl" or str(tool) != path:
        raise ValueError("Invalid simctl path")
    tool = tool.resolve(strict=True)
    if tool.name != "simctl" or not tool.is_relative_to(developer):
        raise ValueError("Expected simctl in selected Xcode")
    if not tool.is_file() or not os.access(tool, os.X_OK):
        raise ValueError("Expected executable simctl in selected Xcode")
    return IdentityCommand(identity_environment(developer), direct_path=str(tool))


def hosted_macos():
    return (
        sys.platform == "darwin"
        and os.environ.get("GITHUB_ACTIONS") == "true"
        and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted"
        and os.environ.get("RUNNER_OS") == "macOS"
    )


def stop_if_running(process):
    running = True
    try:
        running = process.poll() is None
    finally:
        if running:
            process.kill()


def load_getenv_help(executable, deadline):
    started = time.monotonic()
    cutoff = min(started + 10, deadline)
    outcome = "failed"
    try:
        if started >= cutoff:
            raise subprocess.TimeoutExpired("help getenv", 0)
        with subprocess.Popen(
            [executable.direct_path, "help", "getenv"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            env=executable.env,
        ) as process:
            try:
                remaining = cutoff - time.monotonic()
                if remaining <= 0:
                    raise subprocess.TimeoutExpired("help getenv", cutoff - started)
                code = process.wait(timeout=remaining)
            finally:
                stop_if_running(process)
        if code != 0:
            raise subprocess.CalledProcessError(code, "help getenv")
        if time.monotonic() > cutoff:
            raise subprocess.TimeoutExpired("help getenv", cutoff - started)
        outcome = "completed"
    except subprocess.TimeoutExpired:
        outcome = "timed out"
        raise
    finally:
        print(f"simctl help getenv {outcome} in {time.monotonic() - started:.3f}s")


class IdentityLaunchExpired(subprocess.TimeoutExpired):
    pass


def unique_log_fields(fields):
    record = dict(fields)
    if len(record) != len(fields):
        raise ValueError("Duplicate log field")
    return record


def log_time():
    try:
        return time.time()
    except OSError:
        return 0


class IdentityLogResult(NamedTuple):
    outcome: str
    activity: str = "unavailable"


@dataclass
class IdentityLog:
    path: str
    pid: int = 0
    start: float = 0
    end: float = 0

    def matches(self, record):
        if not isinstance(record, dict) or record.get("eventType") != "logEvent":
            return False
        for pid in (record["processID"], record.get("processIdentifier", self.pid), record.get("pid", self.pid)):
            if type(pid) is not int or pid != self.pid:
                return False
        if record.get("process", "simctl") != "simctl" or record["processImagePath"] != self.path:
            return False
        stamp = datetime.strptime(record["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z")
        return self.start <= stamp.timestamp() < self.end and isinstance(record["eventMessage"], str)

    def classify(self, data, deadline):
        patterns = {
            "service connection": r"\bconnect(?:ion|ing|ed)?\b.*\bCoreSimulatorService\b",
            "device lookup": r"\b(?:device lookup|looking up device|deviceWithUDID)\b",
            "spawn": r"\b(?:posix_)?spawn(?:ed|ing)?\b",
            "IPC timeout": r"\b(?:XPC|IPC)\b.*\b(?:timeout|timed out)\b",
        }
        observed = set()
        matched = False
        for line in data.splitlines():
            if time.monotonic() > deadline:
                return IdentityLogResult("late completion")
            try:
                record = json.loads(line, object_pairs_hook=unique_log_fields)
                if not self.matches(record):
                    continue
            except (KeyError, TypeError, ValueError, OverflowError):
                continue
            matched = True
            for category, pattern in patterns.items():
                if re.search(pattern, record["eventMessage"], re.I):
                    observed.add(category)
            if record.get("messageType") in ("Error", "Fault"):
                observed.add("error")
        if not matched:
            return IdentityLogResult("no matching records", "unclassified")
        if not observed:
            return IdentityLogResult("matched but unclassified activity", "unclassified")
        activity = ", ".join(key for key in (*patterns, "error") if key in observed)
        return IdentityLogResult("recognized activity", activity)

    def activity(self):
        if type(self.pid) is not int or self.pid <= 0:
            return IdentityLogResult("ineligible query")
        if not 0 < self.start < self.end <= log_time() <= self.start + 60:
            return IdentityLogResult("ineligible query")
        reference = datetime(2001, 1, 1, tzinfo=timezone.utc).timestamp()
        predicate = (
            f"processIdentifier == {self.pid} AND processImagePath == {json.dumps(self.path)} "
            f'AND date >= CAST({self.start - reference:.9f}, "NSDate") '
            f'AND date < CAST({self.end - reference:.9f}, "NSDate")'
        )
        command = [
            "/usr/bin/log", "show", "--style", "ndjson", "--info", "--debug",
            "--last", "1m", "--predicate", predicate,
        ]
        deadline = time.monotonic() + 10
        try:
            reader = subprocess.Popen(
                command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env={}
            )
        except Exception:
            return IdentityLogResult("launch failure")
        with reader:
            try:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return IdentityLogResult("budget exhausted at launch")
                data, _ = reader.communicate(timeout=remaining)
            except subprocess.TimeoutExpired:
                return IdentityLogResult("wait timeout")
            finally:
                stop_if_running(reader)
        if reader.returncode != 0:
            return IdentityLogResult("nonzero exit")
        if time.monotonic() > deadline:
            return IdentityLogResult("late completion")
        result = self.classify(data, deadline)
        if time.monotonic() > deadline:
            return IdentityLogResult("late completion")
        return result

    def report(self):
        try:
            result = self.activity()
        except Exception:
            result = IdentityLogResult("reader error")
        with suppress(OSError, ValueError):
            print(f"Identity log outcome: {result.outcome}")
        return result.activity


def run_identity(args, started, cutoff, env, log):
    launched = None
    expired = None
    child = "unavailable"
    try:
        with ExitStack() as cleanup:
            process = subprocess.Popen(
                args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env
            )
            cleanup.callback(process.wait)
            cleanup.callback(process.stdout.close)
            try:
                if log is not None:
                    log.start = log_time()
                launched = time.monotonic()
                remaining = cutoff - launched
                if remaining <= 0:
                    raise IdentityLaunchExpired("getenv", cutoff - started)
                output, _ = process.communicate(timeout=remaining)
            except subprocess.TimeoutExpired as error:
                expired = error
                if log is not None:
                    log.end = log_time()
                raise
            finally:
                finished = launched if isinstance(expired, IdentityLaunchExpired) else time.monotonic()
                try:
                    child = "running" if process.poll() is None else "exited"
                finally:
                    if child != "exited":
                        process.kill()
    except subprocess.TimeoutExpired:
        if log is not None and child == "running" and process.returncode is not None:
            log.pid = process.pid
        raise
    except OSError as error:
        if expired is None:
            raise
        print("Identity cleanup failed")
        raise expired from error
    finally:
        ended = time.monotonic()
        if launched is None:
            launched = ended
            finished = ended
        print(
            f"Identity timing: launch {launched - started:.3f}s, wait {finished - launched:.3f}s, "
            f"cleanup {ended - finished:.3f}s, child {child}"
        )
    result = subprocess.CompletedProcess(args, process.returncode, output)
    result.check_returncode()
    return result


def simctl(command, *arguments, timeout, deadline=None, observer=None, executable=None):
    output = subprocess.PIPE if command in ("list", "getenv", "bootstatus") else subprocess.DEVNULL
    env = None
    if command == "getenv" and executable is None:
        env = identity_environment(selected_developer())
    started = time.monotonic()
    if deadline is not None:
        timeout = min(timeout, deadline - started)
        if timeout <= 0:
            print(f"Boot deadline reached before simctl {command}")
            raise subprocess.TimeoutExpired(command, 0)
    result = None
    log = None
    try:
        path = executable.direct_path if executable is not None else None
        launcher = [path] if path is not None else ["xcrun", "simctl"]
        args = [*launcher, command, *arguments]
        if observer is not None:
            result = observer.run(args, deadline, timeout)
        elif executable is not None:
            if path is not None and hosted_macos():
                log = IdentityLog(path)
            cutoff = started + timeout
            if deadline is not None:
                cutoff = min(cutoff, deadline)
            result = run_identity(args, started, cutoff, executable.env, log)
        else:
            result = subprocess.run(
                args,
                check=True,
                stdout=output,
                stderr=subprocess.STDOUT if command == "bootstatus" else subprocess.DEVNULL,
                timeout=timeout,
                env=env,
            )
        if time.monotonic() - started > timeout:
            raise subprocess.TimeoutExpired(command, timeout, output=result.stdout)
    except subprocess.TimeoutExpired as error:
        elapsed = time.monotonic() - started
        activity = log.report() if command == "getenv" and log is not None else None
        print(f"simctl {command} timed out after {elapsed:.3f}s (limit {timeout}s)")
        if command == "bootstatus":
            print(f"Last reported boot phase: {boot_phase(error.output)}")
        elif command == "getenv":
            cause = "wait expired" if result is None else "late success"
            if isinstance(error, IdentityLaunchExpired):
                cause = "launch exhausted"
            print(f"Identity timeout: {cause}, {identity_output(arguments[0], error.output)}")
            if activity is not None:
                with suppress(OSError, ValueError):
                    print(f"Identity log: {activity}")
        raise
    except (OSError, subprocess.CalledProcessError):
        print(f"simctl {command} failed after {time.monotonic() - started:.3f}s")
        raise
    print(f"simctl {command} completed in {time.monotonic() - started:.3f}s")
    return result.stdout


def simulator_states(primary, secondary):
    data = simctl("list", "devices", "available", "-j", timeout=30)
    phones = {}
    for runtime, devices in json.loads(data)["devices"].items():
        for device in devices:
            phone = device["udid"]
            if phone not in (primary, secondary):
                continue
            if phone in phones or not device["isAvailable"]:
                raise ValueError("Ambiguous or unavailable simulator")
            phones[phone] = runtime, device["state"]
    primary_runtime, primary_state = phones[primary]
    secondary_runtime, secondary_state = phones[secondary]
    if primary_runtime != secondary_runtime:
        raise ValueError("Mismatched simulator runtimes")
    return primary_state, secondary_state


def start_secondary_fixture(secondary):
    app = DERIVED_DATA / "Build/Products/Debug-iphonesimulator/RealCoffeeiOS.app"
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    bundle = "io.damao.realcoffee.ios"
    if info["CFBundleIdentifier"] != bundle or info["CFBundleExecutable"] != "RealCoffeeiOS":
        raise ValueError("Unexpected iOS app")
    if info["CFBundleSupportedPlatforms"] != ["iPhoneSimulator"] or info["RCAllowStorageFallback"] != "YES":
        raise ValueError("Expected unsigned simulator build")
    print("Installing secondary iPhone fixture")
    simctl("install", secondary, app, timeout=60)
    print("Starting secondary iPhone fixture")
    try:
        simctl("launch", secondary, bundle, "-rcUITestFixture", timeout=60)
        time.sleep(5)
    finally:
        simctl("terminate", secondary, bundle, timeout=30)
    print("Secondary iPhone fixture terminated")


def validate_phone(phone):
    if not isinstance(phone, str) or str(UUID(phone)) != phone.lower():
        raise ValueError("Invalid simulator identifier")


def check_identity(phone, deadline, *, executable=None):
    identity = simctl(
        "getenv", phone, "SIMULATOR_UDID", timeout=IDENTITY_TIMEOUT, deadline=deadline, executable=executable
    )
    if executable is None:
        identity = identity.strip()
    if not matches_identity(phone, identity):
        print("iPhone identity mismatch")
        raise ValueError("Unexpected simulator")


def check_readiness(phone, deadline, observer=None):
    status = simctl("bootstatus", phone, timeout=BOOT_TIMEOUT, deadline=deadline, observer=observer)
    check_migration(status)


def check_observed_startup(phone, deadline, *, cold, executable, window_only):
    identity_window = deadline - IDENTITY_TIMEOUT
    observer = BootObserver(allow_progress_trigger=not window_only)
    with ThreadPoolExecutor(max_workers=1) as executor:
        readiness = executor.submit(check_readiness, phone, deadline, observer if cold else None)
        readiness.add_done_callback(observer.completed)
        if window_only:
            print("Identity schedule: final window only")
        signaled = observer.signal.wait(max(0, identity_window - time.monotonic()))
        if cold and observer.process is None:
            observer.started.wait(max(0, deadline - time.monotonic()))
        stopped = cold and (observer.process is None or observer.process.poll() is not None)
        running = not stopped and not readiness.done()
        trigger = "final window"
        if not running:
            readiness.result()
            remaining = identity_window - time.monotonic()
            if cold and remaining > 0:
                time.sleep(remaining)
            if not cold:
                trigger = "ready"
        elif cold and signaled and time.monotonic() < identity_window:
            trigger = "system app"
        print(f"Identity trigger: {trigger}, observer running: {'yes' if running else 'no'}")
        if executable is None:
            executable = IdentityCommand(identity_environment(selected_developer()))
        check_identity(phone, deadline, executable=executable)
        readiness.result()


def boot_phone(phone, state, *, primary):
    validate_phone(phone)
    if state not in ("Shutdown", "Booted"):
        print("Unexpected iPhone state")
        raise ValueError("Unexpected simulator state")
    executable = find_primary_simctl() if primary else None
    print(f"Initial iPhone state: {state}")
    started = time.monotonic()
    deadline = started + BOOT_TIMEOUT
    cold = state == "Shutdown"
    hosted_cold = cold and hosted_macos()
    if cold:
        if primary and hosted_cold:
            load_getenv_help(executable, deadline)
        simctl("boot", phone, timeout=BOOT_TIMEOUT, deadline=deadline)
    if primary or hosted_cold:
        window_only = hosted_cold and os.environ.get("IOS_RUNTIME_CACHE_OUTCOME") == "success"
        check_observed_startup(phone, deadline, cold=cold, executable=executable, window_only=window_only)
    else:
        check_identity(phone, deadline)
        check_readiness(phone, deadline)
    elapsed = time.monotonic() - started
    if elapsed > BOOT_TIMEOUT:
        print(f"iPhone boot deadline exceeded after {elapsed:.3f}s")
        raise subprocess.TimeoutExpired("iPhone startup", BOOT_TIMEOUT)
    print(f"iPhone ready in {elapsed:.3f}s")


def prepare_secondary(primary, secondary):
    print("Checking primary and secondary iPhone states")
    primary_state, secondary_state = simulator_states(primary, secondary)
    if primary_state == "Booted":
        print("Shutting down primary iPhone")
        simctl("shutdown", primary, timeout=60)
        primary_state, secondary_state = simulator_states(primary, secondary)
    if primary_state != "Shutdown" or secondary_state != "Shutdown":
        print("Expected both selected iPhones shut down before secondary boot")
        raise ValueError("Unexpected simulator state")
    print("Primary iPhone shut down, waiting for secondary iPhone boot")
    boot_phone(secondary, secondary_state, primary=False)
    start_secondary_fixture(secondary)


def main():
    expected = expected_cases()
    primary = os.environ["PRIMARY"]
    print("Primary iPhone")
    status, first = run(primary, expected, primary=True)
    if os.environ["SECOND_WIDTH"] == "false":
        return status
    secondary = os.environ["SECONDARY"]
    try:
        if UUID(primary) == UUID(secondary):
            print("Expected two distinct iPhones on the primary runtime")
            return status or 1
        prepare_secondary(primary, secondary)
    except subprocess.TimeoutExpired:
        print("Simulator transition timed out")
        return status or 1
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError):
        print("Simulator transition failed")
        return status or 1
    print("Secondary iPhone")
    generator = {name for name in expected if name.startswith(f"{GENERATOR}/")}
    other, second = run(secondary, generator, primary=False)
    if not first or not second or first == second:
        print("Expected different logical widths")
        return status or other or 1
    return status or other


if __name__ == "__main__":
    sys.exit(main())
