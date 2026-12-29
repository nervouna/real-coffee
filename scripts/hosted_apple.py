import json
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path

from hosted import KIT_LIVE_CASES, KIT_SKIP_REASONS, report

ROOT = Path(__file__).resolve().parent.parent
UI = "RealCoffeeiOSUITests"
SUITE_DECLARATION = re.compile(
    r"(?:(?:@\w+(?:\([^)]*\))?|final|open|public|package|internal|fileprivate|private|nonisolated)\s+)*"
    r"(?:class|extension)\s+(?!(?:func|var|let|subscript)\b)(\w+)"
)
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
ENVIRONMENT_STAGES = {
    "EnvironmentNoteTests/orderedOccurrencesKeepExactCopyFormsWithoutRevealing()": {"bytes", "decode", "text"},
    "EnvironmentNoteTests/hostedDetailMasksTheOnlyBodyUntilSourceIsRequested()": {
        "layout", "rows", "mask", "labels", "button", "press", "source",
        "value", "return", "remask", "clipboard", "empty", "multiple",
    },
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


class UnrelatedUIFailures(EvidenceError):
    pass


def capture_cases(expected):
    selected = {}
    for name, allowed in CAPTURES.items():
        matches = expected.intersection(allowed)
        if len(matches) != 1:
            raise EvidenceError(f"Missing or ambiguous case for {name}")
        selected[name] = matches.pop()
    return selected


def discover_cases(directory):
    cases = set()
    for path in directory.rglob("*.swift"):
        suite = None
        for line in path.read_text().splitlines():
            declaration = SUITE_DECLARATION.match(line)
            if declaration:
                suite = declaration[1]
            method = re.search(r"\bfunc\s+(test\w*)\s*\(", line)
            if method:
                cases.add(f"{suite}/{method[1]}()")
    return cases


def ui_cases():
    cases = discover_cases(ROOT / "apple" / UI)
    required = {
        "iOSFilterBarEdgeTests", "iOSGeneratorStableLayoutTests",
        "iOSItemDetailTapTests", "iOSSelectedChipVisibleTests",
    }
    if not required <= {name.split("/")[0] for name in cases}:
        raise EvidenceError("Missing required UI class")
    return cases


def walk(nodes):
    for node in nodes:
        yield node
        yield from walk(node.get("children", []))


def xctest_lines(console, expected):
    lines = defaultdict(list)
    for line in console.splitlines():
        if " error: " not in line and "Test Case '" not in line:
            continue
        match = re.search(r"-\[(?:RealCoffeeiOSUITests\.)?(\w+) (test\w*)\]", line)
        if match:
            name = f"{match[1]}/{match[2]}()"
            if name in expected:
                lines[name].append(line)
    return lines


def duration(case, lines):
    seconds = case.get("durationInSeconds")
    if type(seconds) in (float, int) and 0 <= seconds <= 1800:
        return f"{seconds:.3f}s"
    for line in lines:
        match = re.search(r"\b(?:passed|failed) \(([0-9]{1,4}(?:\.[0-9]+)?) seconds\)\.$", line)
        if match and float(match[1]) <= 1800:
            return f"{float(match[1]):.3f}s"
    match = re.fullmatch(r"([0-9]{1,4}(?:\.[0-9]+)?)s", str(case.get("duration")))
    if match and float(match[1]) <= 1800:
        return f"{float(match[1]):.3f}s"
    return "unknown"


def source_location(target, message):
    directory = ROOT / "apple" / target
    if target == "RealCoffeeKitTests":
        directory = ROOT / "apple/Packages/RealCoffeeKit/Tests" / target
    sources = {path.name: path for path in directory.glob("*.swift") if not path.is_symlink()}
    for filename, line in re.findall(r"(?<![\w.-])(\w+\.swift):([1-9][0-9]{0,5})\b", message):
        path = sources.get(filename)
        if path and path.is_file() and int(line) <= len(path.read_text().splitlines()):
            return f"{filename}:{line}"
    return None


def ui_failure(case, lines):
    messages = [node.get("name", "") for node in walk([case]) if node["nodeType"] == "Failure Message"]
    messages.extend(line for line in lines if " error: " in line)
    details = "\n".join(messages)
    kind = "unknown"
    if re.search(r"\b(timeout|timed out|execution time allowance|time limit exceeded)\b", details, re.I):
        kind = "timeout"
    elif re.search(r"\b(XCTAssert\w*|XCTFail|assertion failed)\b", details, re.I):
        kind = "assertion"
    location = source_location(UI, details)
    if location:
        return f" failure={kind} at {location}"
    return f" failure={kind}"


def require_unit_success(bundle, cases, passed):
    target = bundle["name"]
    if bundle["nodeType"] != "Unit test bundle" or not cases or passed != len(cases):
        raise EvidenceError(f"Incomplete or failed {target}")
    require_consistent_pass(bundle, target)


def require_consistent_pass(root, target):
    for node in walk([root]):
        if node["nodeType"] == "Failure Message" or ("result" in node and node["result"] != "Passed"):
            raise EvidenceError(f"Contradictory {target} results")


def is_live_skip(case):
    return case.get("result") == "Skipped" and case.get("nodeIdentifier") in KIT_LIVE_CASES


def kit_skip_context(nodes, rejected):
    if rejected["nodeType"] == "Test Case" and rejected.get("nodeIdentifier") in KIT_LIVE_CASES:
        return "live-case"
    for case in walk(nodes):
        if case.get("nodeType") != "Test Case":
            continue
        if any(child is rejected for child in walk(case.get("children", []))):
            return "under-live-skip" if is_live_skip(case) else "under-other-case"
    cases = [node for node in walk([rejected]) if node.get("nodeType") == "Test Case"]
    if not cases:
        return "no-cases"
    live = sum(is_live_skip(case) for case in cases)
    if not live:
        return "no-live-skips"
    return "live-skips-only" if live == len(cases) else "mixed-cases"


def kit_diagnostic(nodes, rejected):
    node_type = rejected["nodeType"]
    kind = {
        "Test Plan": "plan",
        "Unit test bundle": "unit-bundle",
        "UI test bundle": "ui-bundle",
        "Test Suite": "suite",
        "Test Case": "case",
        "Failure Message": "failure-message",
        "Skip Message": "skip-message",
        "Activity": "activity",
    }.get(node_type if isinstance(node_type, str) else None, "other")
    status = "missing"
    if "result" in rejected:
        result = rejected["result"]
        status = {
            "Passed": "passed",
            "Skipped": "skipped",
            "Failed": "failed",
            "Expected Failure": "expected-failure",
        }.get(result if isinstance(result, str) else None, "other")
    context = kit_skip_context(nodes, rejected)
    return f"(node={kind} status={status} context={context})"


def direct_failure_message(case):
    children = case.get("children", [])
    if len(children) != 1 or children[0]["nodeType"] != "Failure Message":
        return None
    return children[0]


def has_complete_prefixed_skips(bundle):
    matched = Counter()
    for case in walk([bundle]):
        if case["nodeType"] != "Test Case" or not is_live_skip(case):
            continue
        identifier = case["nodeIdentifier"]
        suite = identifier.split("/")[0]
        message = direct_failure_message(case)
        if message is None or message.get("name") != f"Test skipped: {KIT_SKIP_REASONS[suite]}":
            return False
        matched[identifier] += 1
    return matched == Counter(KIT_LIVE_CASES)


def live_skip_message(case, allow_prefixed):
    message = direct_failure_message(case)
    if message is None:
        return None
    suite = case["nodeIdentifier"].split("/")[0]
    expected = KIT_SKIP_REASONS[suite]
    name = message.get("name")
    if name == expected or (allow_prefixed and name == f"Test skipped: {expected}"):
        if set(message) <= {"nodeType", "name", "children"} and message.get("children", []) == []:
            return message
        category = "extra-fields"
    elif not name:
        category = "empty"
    elif name in KIT_SKIP_REASONS.values():
        category = "wrong-suite"
    elif name == f'Test skipped: "{expected}"':
        category = "quoted-test-skip"
    elif name == f"Test skipped: {expected}":
        category = "test-skip"
    elif name == f"Skipped: {expected}":
        category = "skip"
    elif isinstance(name, str) and expected in name:
        category = "embedded"
    else:
        category = "other"
    report(f"Live skip diagnostic reason={category}")
    return None


def require_kit_success(nodes, bundle, skipped):
    if bundle["nodeType"] != "Unit test bundle":
        raise EvidenceError("Expected RealCoffeeKit unit test bundle")
    allow_prefixed = has_complete_prefixed_skips(bundle)
    live = Counter()
    reasons = []
    for node in walk(nodes):
        kind = node["nodeType"]
        result = node.get("result", "Passed")
        if kind == "Test Case" and node.get("nodeIdentifier") in KIT_LIVE_CASES:
            if result != "Skipped":
                raise EvidenceError(f"Expected offline RealCoffeeKit live skip {kit_diagnostic(nodes, node)}")
            live[node["nodeIdentifier"]] += 1
            message = live_skip_message(node, allow_prefixed)
            if message is not None:
                reasons.append(message)
            continue
        if kind == "Failure Message" and any(node is reason for reason in reasons):
            continue
        if kind == "Test Suite" and result == "Skipped":
            members = [item for item in walk([node]) if item["nodeType"] == "Test Case"]
            if members and all(item.get("result") == "Skipped" for item in members):
                continue
        name = node.get("name")
        misplaced_skip = isinstance(name, str) and name.startswith("Test skipped:")
        if kind == "Failure Message" or misplaced_skip or result != "Passed":
            raise EvidenceError(f"Contradictory RealCoffeeKit results {kit_diagnostic(nodes, node)}")
    if skipped != len(KIT_LIVE_CASES) or live != Counter(KIT_LIVE_CASES):
        raise EvidenceError("Unexpected RealCoffeeKit live skips")


def report_counts(target, cases):
    counts = Counter(case.get("result") for case in cases)
    passed = counts["Passed"]
    skipped = counts["Skipped"]
    report(f"{target} passed {passed}, skipped {skipped}, other {len(cases) - passed - skipped}")
    return counts


def report_ui_cases(cases, expected, console):
    logs = xctest_lines(console, expected)
    for case in cases:
        name = case.get("nodeIdentifier")
        if name in expected:
            status = case.get("result")
            if status not in ("Passed", "Skipped", "Failed"):
                status = "Unknown"
            lines = logs[name]
            summary = f"{name} {status} duration={duration(case, lines)}"
            if status == "Failed":
                summary += ui_failure(case, lines)
            report(summary)


def report_environment_failure(case):
    allowed = ENVIRONMENT_STAGES.get(case.get("nodeIdentifier"))
    if not allowed:
        return
    stages = set()
    for node in walk([case]):
        if node["nodeType"] == "Failure Message":
            markers = re.findall(r"\[environment:([a-z]+)\]", node.get("name", ""))
            stages.update(allowed.intersection(markers))
    report("Environment check failed at " + (",".join(sorted(stages)) or "unknown"))


def check_results(scheme, nodes, console=""):
    for target in BUNDLES[scheme]:
        bundles = [
            node for node in walk(nodes)
            if node["nodeType"] in ("Unit test bundle", "UI test bundle") and node["name"] == target
        ]
        if len(bundles) != 1:
            raise EvidenceError(f"Missing or duplicate {target} result")
        cases = [node for node in walk(bundles) if node["nodeType"] == "Test Case"]
        counts = report_counts(target, cases)
        passed = counts["Passed"]
        skipped = counts["Skipped"]
        if target != UI:
            for node in walk(bundles):
                if node["nodeType"] == "Failure Message":
                    location = source_location(target, node.get("name", ""))
                    if location:
                        print(f"{target} failure at {location}")
            for case in cases:
                name = case.get("nodeIdentifier", "")
                status = case.get("result")
                if re.fullmatch(r"[\w./]+\([\w:]*\)", name) and status in ("Passed", "Skipped", "Failed"):
                    print(f"{target} {name} {status}")
                    if target == "RealCoffeeAppTests" and status == "Failed":
                        report_environment_failure(case)
            if scheme == "RealCoffeeKit":
                require_kit_success(nodes, bundles[0], skipped)
            else:
                require_unit_success(bundles[0], cases, passed)
        if target == UI:
            if bundles[0]["nodeType"] != "UI test bundle":
                raise EvidenceError("Expected UI test bundle")
            expected = ui_cases()
            report_ui_cases(cases, expected, console)
            actual = Counter(case.get("nodeIdentifier") for case in cases)
            if actual != Counter(expected) or passed + counts["Failed"] != len(expected):
                raise EvidenceError("Incomplete UI target")
            required = set(capture_cases(expected).values())
            for case in cases:
                if case["result"] == "Passed":
                    require_consistent_pass(case, target)
                elif case["nodeIdentifier"] in required:
                    raise EvidenceError("Incomplete or failed filter bar tests")
            if passed != len(expected):
                raise UnrelatedUIFailures("UI target failed outside the filter bar tests")
        if not passed or passed + skipped != len(cases):
            raise EvidenceError(f"Incomplete or failed {target}")
        if target == "RealCoffeeAppTests":
            successes = {case.get("nodeIdentifier") for case in cases if case["result"] == "Passed"}
            for name in sorted(WINDOW_CASES):
                if name not in successes:
                    raise EvidenceError(f"Missing {name}")
                report(f"{name} passed")


XCODE_PNG_SUFFIX = re.compile(r"_[0-9]{1,9}_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\.png")


def bounded_count(count):
    return str(count) if count < 100 else "99+"


def capture_filename(manifest, case, name):
    if case not in CAPTURES.get(name, ()):
        raise EvidenceError("Unexpected filter bar case")
    if len(manifest) != 1 or manifest[0]["testIdentifier"] != case:
        raise EvidenceError(f"Unexpected {name} test identifier or entry count={bounded_count(len(manifest))}")
    attachments = manifest[0]["attachments"]
    expected = f"review-{name}"
    selected = []
    counts = Counter()
    for item in attachments:
        label = item["suggestedHumanReadableName"]
        if not label.startswith(expected):
            continue
        suffix = label[len(expected):]
        if suffix in ("", ".png"):
            counts["exact"] += 1
        elif XCODE_PNG_SUFFIX.fullmatch(suffix):
            counts["indexed"] += 1
        else:
            counts["unknown_suffix"] += 1
            continue
        selected.append(item)
    report(
        f"{name} attachments={bounded_count(len(attachments))} exact={bounded_count(counts['exact'])} "
        f"indexed={bounded_count(counts['indexed'])} unknown_suffix={bounded_count(counts['unknown_suffix'])}"
    )
    if len(selected) != 1:
        raise EvidenceError(f"Missing or ambiguous {name}")
    item = selected[0]
    filename = item["exportedFileName"]
    if item.get("isAssociatedWithFailure") is not False or not re.fullmatch(r"[\w-]+\.png", filename):
        raise EvidenceError("Rejected attachment")
    filenames = [attachment["exportedFileName"].casefold() for attachment in attachments]
    if filenames.count(filename.casefold()) != 1:
        raise EvidenceError("Ambiguous attachment file")
    return filename


def select_capture(directory, case, name):
    manifest = json.loads((directory / "manifest.json").read_text())
    source = directory / capture_filename(manifest, case, name)
    if source.is_symlink() or not source.is_file() or source.stat().st_size > 2_000_000:
        raise EvidenceError("Rejected file")
    with source.open("rb") as stream:
        if stream.read(8) != b"\x89PNG\r\n\x1a\n":
            raise EvidenceError("Rejected format")
    return source


def captures(result):
    for name, case in capture_cases(ui_cases()).items():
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


def review(result):
    try:
        captures(result)
    except EvidenceError as error:
        report(str(error))
        return 1
    except (OSError, subprocess.SubprocessError, AttributeError, KeyError, TypeError, ValueError):
        report("Incomplete filter bar evidence")
        return 1
    return 0


def collect(scheme, result, status, console, nodes):
    if nodes is None:
        if scheme != "RealCoffee":
            raise EvidenceError("Missing verified simulator results")
        tests = subprocess.run(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
            check=True, capture_output=True,
        )
        nodes = json.loads(tests.stdout)["testNodes"]
    try:
        check_results(scheme, nodes, console)
    except UnrelatedUIFailures as error:
        if status != 65:
            raise
        report(str(error))
    else:
        if status:
            raise EvidenceError("Command failed despite passing test results")
    if scheme == "RealCoffeeiOS":
        with Path(os.environ["GITHUB_OUTPUT"]).open("a") as output:
            print("review=true", file=output)


def finish(scheme, result, status, console="", *, nodes=None):
    if status:
        report(f"{scheme} xcodebuild exit {status}")
    try:
        collect(scheme, result, status, console, nodes)
    except EvidenceError as error:
        report(str(error))
        return status or 1
    except (OSError, subprocess.SubprocessError, AttributeError, KeyError, TypeError, ValueError):
        report(f"Missing or invalid {scheme} test evidence")
        return status or 1
    return status


def primary_result():
    directory = Path(os.environ["RUNNER_TEMP"])
    if not directory.is_absolute():
        raise EvidenceError("Invalid runner temporary directory")
    return directory / "primary" / "RealCoffeeiOS.xcresult"


def run_macos():
    result = Path(os.environ["RUNNER_TEMP"]) / "RealCoffee.xcresult"
    command = [
        ROOT / "scripts/deadline", "1800", "--", "xcodebuild", "test",
        "-project", "apple/RealCoffee.xcodeproj", "-scheme", "RealCoffee", "-destination", "platform=macOS",
        "-derivedDataPath", ROOT / "build/DerivedData/RealCoffee",
        "-resultBundlePath", result, "-test-timeouts-enabled", "YES",
        "-default-test-execution-time-allowance", "60",
        "-maximum-test-execution-time-allowance", "180", "CODE_SIGNING_ALLOWED=NO",
    ]
    proc = subprocess.run(command, cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
    return finish("RealCoffee", result, proc.returncode)


if __name__ == "__main__":
    if sys.argv[1:] == ["review"]:
        sys.exit(review(primary_result()))
    if sys.argv[1:] == ["RealCoffee"]:
        sys.exit(run_macos())
    sys.exit(1)
