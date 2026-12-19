import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from pathlib import Path

from hosted import report

ROOT = Path(__file__).resolve().parent.parent
UI = "RealCoffeeiOSUITests"
BUNDLES = {
    "RealCoffee": ("RealCoffeeAppTests", "RealCoffeeAutoFillTests"),
    "RealCoffeeKit": ("RealCoffeeKitTests",),
    "RealCoffeeiOS": ("RealCoffeeiOSTests", "RealCoffeeiOSAutoFillTests", UI),
}
WINDOW_CASES = {
    "QuickAccessViewModelTests/aPendingRepromptLeavesNoPlainTextFieldInThePanel()",
    "QuickAccessViewModelTests/focusMovedOffTheSearchFieldIsNotTakenBack()",
    "AutomaticBiometricUnlockTests/lockingWhileActiveStartsNoAttempt()",
}
CAPTURES = {
    "filter-bar-rest": {"iOSFilterBarEdgeTests/testFirstChipRestsInsetFromTheListCardLikeBefore()"},
    "filter-bar-scrolled": {
        "iOSFilterBarEdgeTests/testFilterBarSpansTheListColumnAndChipsLeaveAtItsEdge()",
        "iOSFilterBarEdgeTests/testFilterBarMatchesExpectedEdgesAndChipsScroll()",
    },
}


class EvidenceError(ValueError):
    pass


def ui_cases():
    cases = set()
    required = {
        "iOSFilterBarEdgeTests", "iOSGeneratorStableLayoutTests",
        "iOSItemDetailTapTests", "iOSSelectedChipVisibleTests",
    }
    for path in (ROOT / "apple" / UI).rglob("*.swift"):
        suite = None
        for line in path.read_text().splitlines():
            declaration = re.search(r"\b(?:class|extension)\s+(\w+)", line)
            if declaration:
                suite = declaration[1]
            method = re.search(r"\bfunc\s+(test\w*)\s*\(", line)
            if method:
                cases.add(f"{suite}/{method[1]}()")
                required.discard(suite)
    if required:
        raise EvidenceError("Missing required UI class")
    return cases


def walk(nodes):
    for node in nodes:
        yield node
        yield from walk(node.get("children", []))


def check_results(scheme, nodes):
    for target in BUNDLES[scheme]:
        bundles = [
            node for node in walk(nodes)
            if node["nodeType"] in ("Unit test bundle", "UI test bundle") and node["name"] == target
        ]
        if len(bundles) != 1:
            raise EvidenceError(f"Missing or duplicate {target} result")
        cases = [node for node in walk(bundles) if node["nodeType"] == "Test Case"]
        counts = Counter(case.get("result") for case in cases)
        passed = counts["Passed"]
        skipped = counts["Skipped"]
        report(f"{target} passed {passed}, skipped {skipped}, other {len(cases) - passed - skipped}")
        for node in walk(bundles):
            if node["nodeType"] == "Failure Message":
                location = re.search(r"(\w+\.swift):(\d+)", node.get("name", ""))
                if location:
                    print(f"{target} failure at {location[1]}:{location[2]}")
        if target != UI:
            for case in cases:
                name = case.get("nodeIdentifier", "")
                status = case.get("result")
                if re.fullmatch(r"[\w./]+\([\w:]*\)", name) and status in ("Passed", "Skipped", "Failed"):
                    print(f"{target} {name} {status}")
        if target == UI:
            expected = ui_cases()
            actual = Counter(case.get("nodeIdentifier") for case in cases)
            for case in cases:
                name = case.get("nodeIdentifier")
                if name in expected:
                    status = case.get("result")
                    if status not in ("Passed", "Skipped", "Failed"):
                        status = "Unknown"
                    report(f"{name} {status}")
            if actual != Counter(expected) or passed != len(expected):
                raise EvidenceError("Incomplete UI target")
        if not passed or passed + skipped != len(cases):
            raise EvidenceError(f"Incomplete or failed {target}")
        if target == "RealCoffeeAppTests":
            successes = {case.get("nodeIdentifier") for case in cases if case["result"] == "Passed"}
            for name in sorted(WINDOW_CASES):
                if name not in successes:
                    raise EvidenceError(f"Missing {name}")
                report(f"{name} passed")


def select_capture(directory, case, name):
    manifest = json.loads((directory / "manifest.json").read_text())
    selected = []
    for entry in manifest:
        if entry["testIdentifier"] != case:
            continue
        for item in entry["attachments"]:
            label = item["suggestedHumanReadableName"]
            if label not in (f"review-{name}", f"review-{name}.png"):
                continue
            filename = item["exportedFileName"]
            if item.get("isAssociatedWithFailure") is not False or not re.fullmatch(r"[\w-]+\.png", filename):
                raise EvidenceError("Rejected attachment")
            source = directory / filename
            if source.is_symlink() or not source.is_file() or source.stat().st_size > 2_000_000:
                raise EvidenceError("Rejected file")
            with source.open("rb") as stream:
                if stream.read(8) != b"\x89PNG\r\n\x1a\n":
                    raise EvidenceError("Rejected format")
            selected.append(source)
    if len(selected) != 1:
        raise EvidenceError(f"Missing or ambiguous {name}")
    return selected[0]


def captures(result):
    cases = ui_cases()
    for name, allowed in CAPTURES.items():
        matches = cases.intersection(allowed)
        if len(matches) != 1:
            raise EvidenceError(f"Missing or ambiguous case for {name}")
        case = matches.pop()
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp) / "export"
            subprocess.run([
                "xcrun", "xcresulttool", "export", "attachments", "--path", result,
                "--test-id", case, "--output-path", directory,
            ], check=True, capture_output=True)
            source = select_capture(directory, case, name)
            destination = Path(os.environ["REVIEW_DIR"]) / f"{name}.png"
            subprocess.run(["swift", "scripts/filter_capture.swift", source, destination],
                           check=True, capture_output=True)
            report(f"Collected {name}.png")


def collect(scheme, result, successful):
    tests = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
        check=True, capture_output=True,
    )
    check_results(scheme, json.loads(tests.stdout)["testNodes"])
    if successful and scheme == "RealCoffeeiOS":
        captures(result)


def finish(scheme, result, status):
    if status:
        report(f"{scheme} xcodebuild exit {status}")
    try:
        collect(scheme, result, status == 0)
    except EvidenceError as error:
        report(str(error))
        return status or 1
    except (OSError, subprocess.SubprocessError, KeyError, TypeError, ValueError):
        report(f"Missing or invalid {scheme} test evidence")
        return status or 1
    return status


def run(scheme, simulator=None):
    destination = "platform=macOS"
    if simulator:
        destination = f"platform=iOS Simulator,id={simulator}"
    result = Path(os.environ["RUNNER_TEMP"]) / f"{scheme}.xcresult"
    command = [ROOT / "scripts/deadline", "1800", "--", "xcodebuild", "test"]
    directory = ROOT
    derived = "RealCoffee"
    if scheme == "RealCoffeeKit":
        directory = ROOT / "apple/Packages/RealCoffeeKit"
        derived = "RealCoffeeKit"
    else:
        command.extend(["-project", "apple/RealCoffee.xcodeproj"])
    command.extend([
        "-scheme", scheme, "-destination", destination,
        "-derivedDataPath", ROOT / "build/DerivedData" / derived,
        "-resultBundlePath", result, "-test-timeouts-enabled", "YES",
        "-default-test-execution-time-allowance", "60",
        "-maximum-test-execution-time-allowance", "180", "CODE_SIGNING_ALLOWED=NO",
    ])
    proc = subprocess.run(command, cwd=directory, stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    return finish(scheme, result, proc.returncode)


if __name__ == "__main__":
    sys.exit(run(*sys.argv[1:]))
