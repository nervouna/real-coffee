import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import time
from collections import Counter
from contextlib import ExitStack
from pathlib import Path
from select import select
from uuid import UUID
from xml.parsers.expat import ExpatError

import generator_capture
import hosted_apple
from generator_capture import unique_fields

DERIVED_DATA = Path("build/DerivedData/RealCoffee")
BOOT_TIMEOUT = 180
IDENTITY_TIMEOUT = 30
IOS_VERSION = "26.5"
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-" + IOS_VERSION.replace(".", "-")
PRIMARY_MODEL = "iPhone 17"
SECONDARY_MODEL = "iPhone 17 Pro Max"
BOOT_RECORD = re.compile(
    rb"(?:\[\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}\] )?"
    rb"Status=(\d+), isTerminal=(YES|NO), Elapsed=\d\d:[0-5]\d\."
)
KIT_LIVE_CASES = {
    "VaultStoreLiveTests/signsInSyncsAndListsTheSeededLogin()",
    "VaultStoreLiveTests/wrongMasterPasswordFailsAndLeavesTheStoreSignedOut()",
    "VaultStoreLiveWriteTests/createdItemReachesTheServer()",
    "VaultStoreLiveWriteTests/lockHidesItemsAndPasswordUnlockRestoresThem()",
    "VaultStoreLiveWriteTests/signOutClearsTheStoreAndTheKeychain()",
}
EVIDENCE_ERRORS = (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError, RuntimeError, AttributeError)
UI = "RealCoffeeiOSUITests"
FILTER_EDGE_CASE = "iOSFilterBarEdgeTests/testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge()"
FILTER_MOTION = re.compile(
    r"Filter motion (unknown|stationary|departed|returned|redeparted) reveal "
    r"(unobserved|unplaced|before|during|after|before-during|before-after|during-after|before-during-after)"
)
FILTER_ERROR = re.compile(
    rb"^(?:[^:\r\n]*/)?iOSFilterBarEdgeTests\.swift:([1-9][0-9]{0,4}):(?:[0-9]+:)? error: "
    rb"(?:-\[(?:RealCoffeeiOSUITests\.)?iOSFilterBarEdgeTests (\w+)\]"
    rb"|(?:RealCoffeeiOSUITests\.)?iOSFilterBarEdgeTests\.(\w+)\(\))",
    re.MULTILINE,
)
GENERATOR = "iOSGeneratorStableLayoutTests"
GENERATOR_TEST_ERROR = re.compile(
    rb"^(?:[^:\r\n]*/)?iOSGeneratorStableLayoutTests\.swift:([1-9][0-9]{0,4}):(?:[0-9]+:)? error: "
    rb"(?:-\[|(?:RealCoffeeiOSUITests\.)?iOSGeneratorStableLayoutTests\.)",
    re.MULTILINE,
)
GENERATOR_COMPILE_ERROR = re.compile(
    rb"^(?:/[^:\r\n]*/|\./)?apple/(?:RealCoffeeiOS/Fixture/(iOSGeneratorReviewControl\.swift)"
    rb"|RealCoffeeiOSUITests/(iOSGeneratorStableLayoutTests\.swift))"
    rb":([1-9][0-9]{0,4}):[1-9][0-9]{0,4}: error: "
    rb"(?!-\[|(?:RealCoffeeiOSUITests\.)?iOSGeneratorStableLayoutTests\.)",
    re.MULTILINE,
)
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
    SLIDER_CASE: (
        "slider",
        rb"controls|discover|initial-drag|measure|correct|taps|remeasure|no-correction|minimum-ready|drag-[048]|complete",
    ),
}


def expected_cases():
    cases = hosted_apple.discover_cases(Path("apple", UI))
    if not REQUIRED <= cases:
        sys.exit("Missing required generator cases")
    return cases


def walk(nodes):
    if not isinstance(nodes, list):
        raise ValueError("Expected test nodes")
    for node in nodes:
        if not isinstance(node, dict):
            raise ValueError("Invalid test node")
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


SURFACE_OBSTRUCTIONS = {
    "surface-hit", "surface-layer-fixtures", "surface-list", "surface-list-bounds", "surface-layers",
    "surface-visibility", "surface-stepper-range", "surface-visual", "raster",
}
LAYER_DIAGNOSTICS = (
    r"branch-(?:identity|placement|geometry|animation|visibility|mask|filter|rasterization|subclass|clip|border)"
    r"|sibling-(?:identity|geometry|animation|filter|rasterization|shadow|subclass|unbounded-subclass|contents"
    r"|unbounded-contents|background|border|shape|shape-geometry|display)"
    r"|window-(?:equal|different|unavailable)"
    r"|sibling-site-(?:same-cell|other-cell|reusable-view|unidentified)-bounds-(?:overlap|disjoint|unknown)"
)
CAPTURE_FAILURES = SURFACE_OBSTRUCTIONS | {
    "inactive", "source", "app-visibility", "foreign-window", "surface-bounds", "capture-channel", "ax-snapshot",
    "ax-markers", "ax-marker-frame",
    "ax-bounds", "ax-obstruction", "ax-obstruction-modal", "ax-obstruction-branch-control",
    "ax-obstruction-leaf-control", "ax-obstruction-leaf-identity", "ax-obstruction-leaf-frame",
    "ax-obstruction-label-frame", "ax-obstruction-label-duplicate", "surface-row",
    "proof-response", "proof-request", "proof-binding", "proof-bounds", "proof-format", "proof-transport",
    "proof-payload", "unstable", "live-slider-identity", "live-slider-frame", "live-slider-hit",
    "live-stepper-identity", "live-stepper-frame", "live-stepper-label", "live-stepper-actions",
    "live-stepper-action-frame", "live-stepper-action-state", "live-stepper-action-hit", "live-stepper-action-unstable",
    "ax-output-identity", "ax-output-value", "ax-regenerate-identity", "ax-regenerate-frame", "ax-slider-identity",
    "ax-slider-frame", "ax-stepper-identity", "ax-stepper-frame", "ax-stepper-label", "ax-host-frame",
    "ax-control-containment", "ax-output-separation", "ax-host-overlap",
}
CAPTURE_DIAGNOSTIC = r"(?:slider|stepper)-(?:hit|ink|marker|proof)-host-(?:left|top|right|bottom)-(?:1px|2to3px|4to12px|over12px)"
CAPTURE_PASS = {"captured", "slider-proof-verified", "stepper-proof-verified", "ax-obstruction-clear"}
AX_EDGE = r"(?:unknown|equal|inside|contains|above|below|beside|vertical|top|bottom|side)"
AX_ANCESTRY = r"(?:unknown|sibling|cell|list|branch|window|separate)"
LEAF_DIAGNOSTIC = (
    r"ax-leaf-(?:before|after)-overflow|(?P<leaf_slot>ax-leaf-(?:before|after)-[1-8]-(?:stepper|slider))"
    r"_ax-obstruction-(?:leaf-(?:control|identity|frame)|label-(?:frame|duplicate))"
    rf"_parent-(?:window|cell|list|other|element)-{AX_EDGE}_enclosing-{AX_EDGE}"
    rf"_control-{AX_ANCESTRY}_marker-{AX_ANCESTRY}_host-{AX_EDGE}_ink-{AX_EDGE}"
)
CAPTURE_STAGE = re.compile(
    r"Generator capture (8|128) (" + "|".join(sorted(CAPTURE_FAILURES | CAPTURE_PASS))
    + "|" + CAPTURE_DIAGNOSTIC + "|" + LEAF_DIAGNOSTIC
    + "|(?:slider|stepper)-(?:" + "|".join(sorted(SURFACE_OBSTRUCTIONS))
    + "|surface-(?:model|presentation)-(?:" + LAYER_DIAGNOSTICS + ")))"
)
ACTIVITY_FIELDS = {"activities", "childActivities", "subactivities", "subActivities", "testActivities", "activity"}


def length_capture_stages(record):
    stages = set()
    leaves = {}
    pending = [(record, isinstance(record, list))]
    while pending:
        node, activity = pending.pop()
        if isinstance(node, list):
            pending.extend((item, activity) for item in node)
        elif isinstance(node, dict):
            if node.get("testIdentifier", LENGTH_CASE) != LENGTH_CASE:
                raise ValueError("Unexpected generator activity case")
            title = node.get("title")
            match = CAPTURE_STAGE.fullmatch(title) if activity and isinstance(title, str) else None
            if match:
                length, stage = int(match[1]), match[2]
                slot = match["leaf_slot"]
                if slot is None:
                    stages.add((length, stage))
                elif leaves.setdefault((length, slot), stage) != stage:
                    leaves[length, slot] = None
            for key, value in node.items():
                if key not in ("attachments", "attachment") and isinstance(value, (dict, list)):
                    pending.append((value, key in ACTIVITY_FIELDS))
    stages.update((length, stage) for (length, _), stage in leaves.items() if stage is not None)
    return stages


def report_capture_stages(activities):
    try:
        record = json.loads(activities, object_pairs_hook=unique_fields)
        stages = length_capture_stages(record)
    except (ValueError, RecursionError):
        stages = set()
    if not stages:
        print("Generator capture diagnostics unavailable")
    for length, stage in sorted(stages):
        print(f"Generator capture {length} {stage}")


def report_filter_motion(result):
    observations = []

    def collect(fields):
        record = unique_fields(fields)
        if "testIdentifier" in record and record["testIdentifier"] != FILTER_EDGE_CASE:
            raise ValueError("Unexpected filter activity case")
        title = record.get("title")
        if isinstance(title, str) and FILTER_MOTION.fullmatch(title):
            observations.append(title)
        return record

    try:
        activities = test_activities(result, FILTER_EDGE_CASE)
        json.loads(activities, object_pairs_hook=collect)
    except (OSError, subprocess.SubprocessError, ValueError, RecursionError):
        observations.clear()
    if len(observations) == 1:
        print(observations[0])
    else:
        print("Filter motion unknown reveal unknown")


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


def reject(reason):
    print(reason)
    raise ValueError(reason)


def verified_tests(result, phone, model):
    if result.is_symlink() or not result.is_dir():
        reject("Missing test result")
    data = subprocess.check_output(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
        stderr=subprocess.PIPE,
    )
    tests = json.loads(data, object_pairs_hook=unique_fields)
    if not isinstance(tests, dict) or not isinstance(tests.get("devices"), list) or not tests["devices"]:
        reject("Missing test destination")
    if len(tests["devices"]) != 1:
        reject("Multiple test destinations")
    device = tests["devices"][0]
    if not isinstance(device, dict):
        reject("Malformed test destination")
    actual = device.get("deviceId")
    if not isinstance(actual, str) or actual.lower() != phone.lower():
        reject("Test device ID mismatch")
    if device.get("modelName") != model:
        reject("Test model mismatch")
    if device.get("osVersion") != IOS_VERSION:
        reject("Test runtime mismatch")
    if not isinstance(device.get("deviceName"), str) or not device["deviceName"].strip():
        reject("Missing test device name")
    if "platform" in device and device["platform"] != "iOS Simulator":
        reject("Test platform mismatch")
    print(f"Verified test destination {model}, iOS {IOS_VERSION}")
    if not isinstance(tests["testNodes"], list):
        reject("Invalid test nodes")
    return tests["testNodes"]


def report_kit(nodes):
    bundles = [
        node for node in walk(nodes)
        if node["nodeType"] == "Unit test bundle" and node["name"] == "RealCoffeeKitTests"
    ]
    if len(bundles) != 1:
        reject("Missing or duplicate Kit bundle")
    cases = [node for node in walk(bundles) if node["nodeType"] == "Test Case"]
    regular = [case for case in cases if case["nodeIdentifier"] not in KIT_LIVE_CASES]
    passed = sum(case.get("result") == "Passed" for case in regular)
    skipped = Counter(case["nodeIdentifier"] for case in cases if case.get("result") == "Skipped")
    live = sum(skipped[name] for name in KIT_LIVE_CASES)
    print(f"RealCoffeeKitTests passed {passed}/{len(cases)}, live skipped {live}")
    if skipped != Counter(KIT_LIVE_CASES):
        reject("Unexpected Kit live skips")
    return passed > 0 and passed + live == len(cases)


def report(result, nodes, expected, primary, output):
    targets = [UI]
    if primary:
        targets.extend(["RealCoffeeiOSTests", "RealCoffeeiOSAutoFillTests"])
    valid = True
    widths = set()
    if not primary and any(node["nodeType"] == "Unit test bundle" and node.get("children") for node in walk(nodes)):
        print("Unexpected secondary unit tests")
        valid = False
    if not primary and sum(node["nodeType"] == "Test Case" for node in walk(nodes)) != len(expected):
        print("Unexpected secondary test count")
        valid = False
    for target in targets:
        kind = "UI test bundle" if target == UI else "Unit test bundle"
        bundles = [
            node for node in walk(nodes)
            if node["nodeType"] == kind and node["name"] == target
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
            if not primary and status == "Passed":
                hosted_apple.require_consistent_pass(case, UI)
            if status not in ("Passed", "Skipped", "Failed"):
                status = "Unknown"
            seconds = case.get("durationInSeconds")
            duration = f" {seconds:.3f}s" if isinstance(seconds, (float, int)) else ""
            reason = failure(case) if status == "Failed" else ""
            print(f"{name} {status}{duration}{reason}")
            if primary and name == FILTER_EDGE_CASE and status in ("Passed", "Failed"):
                report_filter_motion(result)
            if status == "Failed" and name.startswith("iOSFilterBarEdgeTests/"):
                report_filter_locations(name, output)
            if name not in REQUIRED:
                continue
            try:
                activities = test_activities(result, name)
            except (OSError, subprocess.SubprocessError):
                print(f"{name} activities unavailable")
                activities = b""
            if primary and name == LENGTH_CASE:
                report_capture_stages(activities)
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


def xcodebuild(command, *, hosted=False):
    action = command[1]
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    if not runner_temp.is_absolute():
        raise ValueError("Expected an absolute runner temporary directory")
    command.extend([
        "CODE_SIGNING_ALLOWED=NO",
        "COMPILATION_CACHE_ENABLE_CACHING=YES",
        f"COMPILATION_CACHE_CAS_PATH={runner_temp / 'RealCoffeeCompilationCache.noindex'}",
        f"MODULE_CACHE_DIR={runner_temp / 'RealCoffeeModuleCache.noindex'}",
        "COMPILER_INDEX_STORE_ENABLE=NO",
    ])
    if hosted:
        command = [hosted_apple.ROOT / "scripts/deadline", "1800", "--", *command]
    started = time.monotonic()
    try:
        options = {}
        key = "TEST_RUNNER_RC_GENERATOR_REVIEW"
        if hosted and action == "test" and "RealCoffeeiOS" in command:
            options["env"] = {**os.environ, key: generator_capture.binding()}
        elif key in os.environ:
            options["env"] = os.environ.copy()
            del options["env"][key]
        process = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, **options)
    except OSError:
        print(f"xcodebuild {action} failed after {time.monotonic() - started:.3f}s")
        raise
    print(f"xcodebuild {action} completed in {time.monotonic() - started:.3f}s")
    print(f"xcodebuild exit {process.returncode}")
    if process.returncode and action in ("test", "build-for-testing") and "RealCoffeeiOS" in command:
        locations = {(app or ui, int(line)) for app, ui, line in GENERATOR_COMPILE_ERROR.findall(process.stdout or b"")}
        for filename, line in sorted(locations):
            print(f"Generator Swift compile error at {filename.decode('ascii')}:{line}")
    return process


def run_tests(command, phone, model, expected=None, *, hosted=False):
    code = 0
    try:
        validate_phone(phone)
        with ExitStack() as stack:
            if hosted and expected is not None:
                result = hosted_apple.primary_result()
                result.parent.mkdir(mode=0o700)
            else:
                directory = stack.enter_context(tempfile.TemporaryDirectory())
                result = Path(directory) / "tests.xcresult"
            command.extend(["-resultBundlePath", result])
            process = xcodebuild(command, hosted=hosted)
            code = process.returncode
            if hosted and expected is None and code == 0:
                with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                    print("kit_command_passed=true", file=output)
            if code and expected is not None:
                locations = {int(line) for line in GENERATOR_TEST_ERROR.findall(process.stdout)}
                for line in sorted(locations):
                    print(f"Generator diagnostic at {GENERATOR}.swift:{line}")
            nodes = verified_tests(result, phone, model)
            if expected is None:
                valid = report_kit(nodes)
                width = None
            else:
                valid, width = report(result, nodes, expected, model == PRIMARY_MODEL, process.stdout)
            if hosted:
                scheme = "RealCoffeeKit" if expected is None else "RealCoffeeiOS"
                console = process.stdout.decode(errors="replace")
                status = hosted_apple.finish(scheme, result, code, console, nodes=nodes)
                if width:
                    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                        print(f"width={width}", file=output)
                return status or int(not valid), width
            return code or int(not valid), width
    except EVIDENCE_ERRORS:
        print("Missing or invalid test evidence")
        return code or 1, None


def run_kit(*, hosted=False):
    phone = os.environ["PRIMARY"]
    derived = Path(os.environ["GITHUB_WORKSPACE"]) / "build/DerivedData/RealCoffeeKit"
    command = [
        "xcodebuild", "test", "-scheme", "RealCoffeeKit",
        "-destination", f"platform=iOS Simulator,id={phone}", "-derivedDataPath", derived,
        "-jobs", "2", "-parallel-testing-enabled", "NO",
    ]
    if hosted:
        command.extend([
            "-test-timeouts-enabled", "YES",
            "-default-test-execution-time-allowance", "60", "-maximum-test-execution-time-allowance", "180",
        ])
    code, _ = run_tests(command, phone, PRIMARY_MODEL, hosted=hosted)
    return code


def app_command(action, phone, derived):
    command = [
        "xcodebuild", action, "-project", "apple/RealCoffee.xcodeproj", "-scheme", "RealCoffeeiOS",
        "-destination", f"id={phone}", "-derivedDataPath", derived,
        "-jobs", "2", "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
        "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "180",
    ]
    if action != "test":
        command.extend(["-configuration", "Debug", f"-only-testing:{UI}/{GENERATOR}"])
    return command


def build_secondary(phone, derived):
    command = app_command("build-for-testing", phone, derived)
    xcodebuild(command).check_returncode()


def run(phone, expected, primary, derived, *, hosted=False):
    if not phone:
        print("Missing required iPhone on the primary runtime")
        return 1, None
    action = "test" if primary else "test-without-building"
    command = app_command(action, phone, derived)
    model = PRIMARY_MODEL if primary else SECONDARY_MODEL
    return run_tests(command, phone, model, expected, hosted=hosted)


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


def find_simctl():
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
    return str(tool), identity_environment(developer)


def stop_if_running(process):
    running = True
    try:
        running = process.poll() is None
    finally:
        if running:
            process.kill()


def check_identity_deadline(started, deadline):
    cutoff = min(deadline, started + IDENTITY_TIMEOUT)
    if time.monotonic() >= cutoff:
        raise subprocess.TimeoutExpired("bootstatus", cutoff - started)
    return cutoff


class BootStatus:
    def __init__(self, phone, model):
        self.model = model.encode("ascii")
        self.phone = phone.encode("ascii")
        self.pending = b""
        self.verified = False
        self.ready = False
        self.phase = "unavailable"
        self.progress = False

    def record(self, line):
        if not self.verified:
            header = re.fullmatch(rb"Monitoring boot status for ([^()\r\n]+) \(([a-fA-F0-9-]+)\)\.", line)
            if not header:
                reject("Malformed boot header")
            if header[1] != self.model:
                reject("Boot model mismatch")
            if header[2].lower() != self.phone.lower():
                reject("Boot device ID mismatch")
            self.verified = True
            return
        if b"Monitoring boot status" in line:
            reject("Duplicate boot header")
        if not line.strip():
            return
        if line.strip() == b"Finished" and self.ready:
            return
        if self.ready or line.strip() == b"Finished":
            reject("Conflicting boot records")
        if line == b"Device already booted, nothing to do." and not self.progress:
            self.ready = True
            self.phase = "finished"
            return
        if b"Status=" not in line and b"isTerminal=" not in line:
            if b"already booted" in line:
                reject("Conflicting boot records")
            return
        match = BOOT_RECORD.fullmatch(line)
        if not match:
            reject("Malformed boot record")
        code, terminal = match.groups()
        self.progress = True
        self.ready = code == b"4294967295"
        if self.ready != (terminal == b"YES"):
            reject("Unexpected terminal status")
        phases = {b"1": "backboard", b"2": "data migration", b"4": "system app", b"4294967295": "finished"}
        self.phase = phases.get(code, "unknown")

    def observe(self, chunk):
        if self.phase == "unavailable":
            self.phase = "unknown"
        self.pending += chunk
        if b"Data Migration Failed" in self.pending or re.search(rb"\bStatus=3,", self.pending):
            print("iPhone migration failed")
            raise ValueError("Incomplete simulator boot")
        lines = self.pending.split(b"\n")
        self.pending = lines.pop()
        for line in lines:
            self.record(line.removesuffix(b"\r"))

    def read(self, descriptor, started, deadline):
        identity_deadline = check_identity_deadline(started, deadline)
        while True:
            cutoff = deadline if self.verified else identity_deadline
            remaining = cutoff - time.monotonic()
            if remaining < 0 or not select([descriptor], [], [], remaining)[0]:
                raise subprocess.TimeoutExpired("bootstatus", cutoff - started)
            chunk = os.read(descriptor, 4096)
            if not chunk:
                return cutoff
            was_verified = self.verified
            self.observe(chunk)
            now = time.monotonic()
            if now > cutoff:
                raise subprocess.TimeoutExpired("bootstatus", cutoff - started)
            if self.verified and not was_verified:
                print(f"Verified boot identity in {now - started:.3f}s")


def monitor_boot(command, env, status, started, deadline):
    expired = None
    try:
        with ExitStack() as cleanup:
            reader, writer = os.openpty()
            cleanup.callback(os.close, reader)
            try:
                check_identity_deadline(started, deadline)
                process = subprocess.Popen(
                    command, stdin=subprocess.DEVNULL,
                    stdout=writer, stderr=subprocess.STDOUT, bufsize=0, env=env,
                )
                cleanup.callback(process.wait)
                cleanup.callback(stop_if_running, process)
            finally:
                os.close(writer)
            try:
                cutoff = status.read(reader, started, deadline)
                code = process.wait(timeout=max(0, cutoff - time.monotonic()))
            except subprocess.TimeoutExpired as error:
                expired = error
                raise
    except OSError as error:
        if expired is None:
            raise
        print("Boot cleanup failed")
        raise expired from error
    if code:
        print("Boot monitor exited unsuccessfully")
        raise subprocess.CalledProcessError(code, "bootstatus")
    if status.pending:
        reject("Incomplete boot record at EOF")
    if not status.verified:
        reject("Missing boot header")
    if not status.ready:
        reject("Missing terminal boot status")


def boot_phone(phone, state, *, primary):
    validate_phone(phone)
    if state not in ("Shutdown", "Booted"):
        print("Unexpected iPhone state")
        raise ValueError("Unexpected simulator state")
    print(f"Initial iPhone state: {state}")
    started = time.monotonic()
    deadline = started + BOOT_TIMEOUT
    tool, env = find_simctl()
    if time.monotonic() - started > IDENTITY_TIMEOUT:
        raise subprocess.TimeoutExpired("simctl lookup", IDENTITY_TIMEOUT)
    command = [tool, "bootstatus", phone]
    if state == "Shutdown":
        command.append("-b")
    observing = time.monotonic()
    if observing >= deadline:
        raise subprocess.TimeoutExpired("iPhone startup", BOOT_TIMEOUT)
    status = BootStatus(phone, PRIMARY_MODEL if primary else SECONDARY_MODEL)
    try:
        monitor_boot(command, env, status, observing, deadline)
        finished = time.monotonic()
        if finished > deadline:
            raise subprocess.TimeoutExpired("iPhone startup", BOOT_TIMEOUT)
    except subprocess.TimeoutExpired:
        print(f"simctl bootstatus timed out after {time.monotonic() - observing:.3f}s")
        print(f"Last reported boot phase: {status.phase}")
        raise
    except (OSError, subprocess.CalledProcessError, ValueError):
        print(f"simctl bootstatus failed after {time.monotonic() - observing:.3f}s")
        raise
    print(f"simctl bootstatus completed in {finished - observing:.3f}s")
    print(f"iPhone ready in {finished - started:.3f}s")


def simctl(command, *arguments, timeout):
    started = time.monotonic()
    try:
        result = subprocess.run(
            ["xcrun", "simctl", command, *arguments],
            check=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE if command == "list" else subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=timeout,
        )
        if time.monotonic() - started > timeout:
            raise subprocess.TimeoutExpired(command, timeout)
    except subprocess.TimeoutExpired:
        print(f"simctl {command} timed out after {time.monotonic() - started:.3f}s (limit {timeout}s)")
        raise
    except subprocess.CalledProcessError as error:
        print(f"simctl {command} failed after {time.monotonic() - started:.3f}s (exit {error.returncode})")
        raise
    except OSError:
        print(f"simctl {command} failed after {time.monotonic() - started:.3f}s")
        raise
    print(f"simctl {command} completed in {time.monotonic() - started:.3f}s (exit {result.returncode})")
    return result.stdout


def device_type(model):
    return "com.apple.CoreSimulator.SimDeviceType." + model.replace(" ", "-")


def phones_on_runtime(devices, models):
    phones = {}
    counts = Counter()
    for runtime, inventory in devices.items():
        for device in inventory:
            name = device.get("name")
            identifier = device.get("udid")
            if isinstance(identifier, str):
                counts[identifier.lower()] += 1
            if device.get("isAvailable") is not True:
                continue
            if runtime != RUNTIME or name not in models:
                kind = str(device.get("deviceTypeIdentifier"))
                if kind.startswith("com.apple.CoreSimulator.SimDeviceType.iPhone-") and device.get("state") != "Shutdown":
                    reject("Another iPhone is active")
                continue
            validate_phone(identifier)
            if name in phones or device.get("deviceTypeIdentifier") != device_type(name):
                reject("Ambiguous or incorrect simulator model")
            phones[name] = device
    if phones.keys() != models:
        reject("Missing requested iPhone")
    for device in phones.values():
        if counts[device["udid"].lower()] != 1:
            reject("Ambiguous simulator identity")
    return phones


def selected_phones(data, second_width):
    models = {PRIMARY_MODEL}
    if second_width:
        models.add(SECONDARY_MODEL)
    runtimes = [item for item in data["runtimes"] if item.get("identifier") == RUNTIME]
    if len(runtimes) != 1:
        reject("Expected a single selected runtime")
    runtime = runtimes[0]
    if runtime.get("isAvailable") is not True or runtime.get("version") != IOS_VERSION:
        reject("Unavailable iPhone runtime")
    if runtime.get("name") != f"iOS {IOS_VERSION}":
        reject("Unexpected iPhone runtime")
    supported = {(item["name"], item["identifier"]) for item in runtime["supportedDeviceTypes"]}
    if not all((model, device_type(model)) in supported for model in models):
        reject("Unsupported iPhone model")
    phones = phones_on_runtime(data["devices"], models)
    secondary = phones.get(SECONDARY_MODEL)
    if secondary is not None and secondary.get("state") != "Shutdown":
        reject("Expected secondary iPhone to be shut down")
    return phones[PRIMARY_MODEL], secondary


def mask_phone(phone):
    print("::add-mask::" + phone)


def prepare_primary():
    data = json.loads(simctl("list", "-j", timeout=30), object_pairs_hook=unique_fields)
    chosen, secondary = selected_phones(data, os.environ["SECOND_WIDTH"] == "true")
    print(f"Runtime iOS {IOS_VERSION}")
    print(f"Primary {PRIMARY_MODEL}")
    mask_phone(chosen["udid"])
    if secondary is not None:
        print(f"Secondary {SECONDARY_MODEL}")
        mask_phone(secondary["udid"])
    boot_phone(chosen["udid"], chosen.get("state"), primary=True)
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        print("udid=" + chosen["udid"], file=output)
        if secondary is not None:
            print("secondary=" + secondary["udid"], file=output)


def simulator_states(primary, secondary):
    data = simctl("list", "devices", "available", "-j", timeout=30)
    devices = json.loads(data, object_pairs_hook=unique_fields)["devices"]
    phones = phones_on_runtime(devices, {PRIMARY_MODEL, SECONDARY_MODEL})
    first, second = phones[PRIMARY_MODEL], phones[SECONDARY_MODEL]
    if first["udid"] != primary or second["udid"] != secondary:
        reject("Unexpected simulator identity")
    return first["state"], second["state"]


def start_secondary_fixture(secondary, derived):
    app = derived / "Build/Products/Debug-iphonesimulator/RealCoffeeiOS.app"
    executable = app / "RealCoffeeiOS"
    plist = app / "Info.plist"
    if app.resolve() != app or executable.is_symlink() or plist.is_symlink():
        raise ValueError("Unexpected iOS app location")
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise ValueError("Missing iOS app executable")
    try:
        with plist.open("rb") as stream:
            info = plistlib.load(stream)
    except (ExpatError, IndexError) as error:
        raise ValueError("Invalid iOS app metadata") from error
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


def prepare_secondary(primary, secondary, derived):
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
    build_secondary(secondary, derived)
    start_secondary_fixture(secondary, derived)


def run_secondary(primary, first):
    other = 0
    try:
        secondary = os.environ["SECONDARY"]
        if UUID(primary) == UUID(secondary):
            print("Expected two distinct iPhones on the primary runtime")
            return 1
        with tempfile.TemporaryDirectory() as directory:
            derived = Path(directory).resolve(strict=True)
            prepare_secondary(primary, secondary, derived)
            print("Secondary iPhone")
            other, second = run(secondary, REQUIRED, primary=False, derived=derived)
    except subprocess.TimeoutExpired:
        print("Simulator transition timed out")
        return other or 1
    except subprocess.CalledProcessError as error:
        print("Simulator transition failed")
        return other or error.returncode or 1
    except EVIDENCE_ERRORS:
        print("Simulator transition failed")
        return other or 1
    if not first or not second or first == second:
        print("Expected different logical widths")
        return other or 1
    return other


def main(*, hosted=False):
    expected = expected_cases()
    primary = os.environ["PRIMARY"]
    print("Primary iPhone")
    status, first = run(primary, expected, primary=True, derived=DERIVED_DATA, hosted=hosted)
    if os.environ["SECOND_WIDTH"] == "false":
        return status
    other = run_secondary(primary, first)
    return status or other


def generator_result():
    phone = os.environ["PRIMARY"]
    validate_phone(phone)
    if os.environ["PRIMARY_WIDTH"] != "402":
        raise ValueError("Unexpected primary width")
    result = hosted_apple.primary_result()
    nodes = verified_tests(result, phone, PRIMARY_MODEL)
    bundles = [node for node in walk(nodes) if node["nodeType"] == "UI test bundle" and node["name"] == UI]
    cases = [node for node in walk(nodes) if node.get("nodeIdentifier") == LENGTH_CASE]
    if len(bundles) != 1 or len(cases) != 1 or not any(node is cases[0] for node in walk(bundles)):
        raise ValueError("Missing or ambiguous length case")
    case = cases[0]
    if case["nodeType"] != "Test Case" or case.get("result") != "Passed":
        raise ValueError("Unverified length case")
    hosted_apple.require_consistent_pass(case, UI)
    return result


def report_capture_failure(record):
    if set(record) != {"binding", "failures"} or record["binding"] != generator_capture.binding():
        return
    failures = record["failures"]
    if not isinstance(failures, dict) or not failures or not failures.keys() <= {"8", "128"}:
        return
    for codes in failures.values():
        if not isinstance(codes, list) or not 1 <= len(codes) <= len(CAPTURE_FAILURES):
            return
        if not all(isinstance(code, str) and code in CAPTURE_FAILURES for code in codes) or len(set(codes)) != len(codes):
            return
    for length in sorted(failures, key=int):
        for code in sorted(failures[length]):
            print(f"Generator capture fallback {length} {code}")


def review_generator():
    created = []
    checkpoint = "eligibility"
    try:
        result = generator_result()
        checkpoint = "attachment-export"
        print("Generator exporter attachment-export started")
        with tempfile.TemporaryDirectory(dir=result.parent) as temp:
            directory = Path(temp) / "export"
            subprocess.run([
                "xcrun", "xcresulttool", "export", "attachments", "--path", result,
                "--test-id", LENGTH_CASE, "--output-path", directory,
            ], check=True, capture_output=True)
            checkpoint = "attachment-validation"
            pair = generator_capture.read_pair(directory, LENGTH_CASE)
        if isinstance(pair, dict):
            report_capture_failure(pair)
            raise ValueError("No captured pair")
        checkpoint = "pair-validation"
        if not isinstance(pair, list):
            raise ValueError("Invalid capture pair record")
        print("Verified generator pair attachment")
        low, high = generator_capture.render_pair(pair)
        checkpoint = "image-write"
        for length, image in ((8, low), (128, high)):
            path = Path(os.environ["REVIEW_DIR"]) / f"generator-length-{length}.png"
            with path.open("xb") as output:
                created.append(path)
                output.write(image)
    except EVIDENCE_ERRORS:
        print(f"Generator exporter {checkpoint} failed")
        for path in created:
            try:
                path.unlink()
            except OSError:
                print("Generator exporter image cleanup failed")
        hosted_apple.report("Missing or invalid primary generator control evidence")
        return 1
    hosted_apple.report(
        f"{LENGTH_CASE} {PRIMARY_MODEL} isolated control renders, 402 pt at 3x, shared origin, lengths 8 and 128"
    )
    return 0


def dispatch(arguments):
    try:
        if arguments == ["review-generator"]:
            return review_generator()
        if arguments == ["prepare"]:
            prepare_primary()
            return 0
        if arguments in (["kit"], ["kit", "--hosted"]):
            return run_kit(hosted="--hosted" in arguments)
        if arguments in ([], ["--hosted"]):
            return main(hosted="--hosted" in arguments)
    except EVIDENCE_ERRORS:
        print("iOS simulator or test evidence unavailable")
    return 1


if __name__ == "__main__":
    sys.exit(dispatch(sys.argv[1:]))
