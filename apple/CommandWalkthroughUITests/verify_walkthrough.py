import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

from hosted_apple import require_consistent_pass, walk

SUITE = "CommandWalkthroughUITests"
CASE = f"{SUITE}/testIntegratedCommands()"
HOST = "CommandWalkthroughHost"
IDENTIFIER = "io.damao.realcoffee.dev.command-walkthrough"
CHECKS = """
guarded fixtureBound ready contextualNote cancelled newFolder folderNamed folderCreated
folderLogin nameFocused draftNamed saved renameFolder renameSelected renameTyped
renamed duplicate duplicateCancelled trashConfirmation trashCancelled confirmedTarget
trashed trashOpened trashSelected backToFolder trashReopened trashReselected restored detailsHidden
quickSearch quickResult handoff itemCopied revealed masked
passwordPage usernamePage pageCopied dismissed
findFocused filtered selectAll textProtected cleared locked terminated
""".split()
FIELDS = """
GITHUB_ACTIONS GITHUB_EVENT_NAME GITHUB_REPOSITORY GITHUB_JOB GITHUB_HEAD_REF GITHUB_BASE_REF
GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_SHA RUNNER_ENVIRONMENT RUNNER_OS RUNNER_ARCH RUNNER_TEMP
RC_COMMAND_INPUT RC_COMMAND_DESTINATION RC_COMMAND_ROOT RC_COMMAND_TREE RC_COMMAND_BASE RC_COMMAND_HEAD
""".split()


class Rejected(ValueError):
    pass


def report_locations(path):
    sources = (
        "CommandRun|CommandWalkthroughHost|CommandState|CommandWalkthroughUITests|TestSupport|"
        "QuickAccessPanelController|LargeTypeWindowController|VaultCommands|MainVaultView|VaultMenuContext"
    )
    pattern = rf"(?<![\w.-])({sources})\.swift:([1-9][0-9]{{0,4}})(?::[0-9]+)?: error:"
    locations = re.findall(pattern, path.read_text(errors="replace"))
    for name, line in sorted(set(locations))[:10]:
        print(f"Command diagnostic {name}.swift:{line}")


def require_target(target, expected):
    if target.get("BlueprintName") != SUITE or target.get("IsUITestBundle") is not True:
        raise Rejected("test target")
    if target.get("UseDestinationArtifacts", False) is not False or target.get("TestBundleDestinationRelativePath"):
        raise Rejected("destination artifacts")
    if target.get("SystemAttachmentLifetime") != "keepNever" or target.get("PreferredScreenCaptureFormat") != "screenshots":
        raise Rejected("automatic capture policy")
    if target.get("SkipTestIdentifiers") or target.get("OnlyTestIdentifiers"):
        raise Rejected("test selection")
    values = target.get("EnvironmentVariables", {})
    if any(values.get(key) != value for key, value in expected.items()):
        raise Rejected("test target environment")


def require_binary(bundle, name, identifier=None):
    binary = bundle / "Contents/MacOS" / name
    if not binary.is_file() or binary.resolve(strict=True) != binary:
        raise Rejected("executable path")
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    if info["CFBundleExecutable"] != name:
        raise Rejected("executable identity")
    if identifier and info["CFBundleIdentifier"] != identifier:
        raise Rejected("bundle identity")


def require_test_bundle(target, products):
    runner = products / "Debug" / f"{SUITE}-Runner.app"
    expected = runner / "Contents/PlugIns" / f"{SUITE}.xctest"
    path = target.get("TestBundlePath", "")
    bundle = Path(path.replace("__TESTROOT__", str(products)).replace("__TESTHOST__", str(runner)))
    if bundle != expected or bundle.resolve(strict=True) != expected:
        raise Rejected("test bundle path")
    require_binary(bundle, SUITE, f"{IDENTIFIER}.tests")


def authorize(root, plan):
    products = root / "DerivedData/Build/Products"
    if plan.parent != products or plan.resolve(strict=True) != plan:
        raise ValueError
    data = plistlib.loads(plan.read_bytes())
    if "TestConfigurations" in data:
        configuration, = data["TestConfigurations"]
        if configuration.get("IsEnabled") is False:
            raise Rejected("disabled test configuration")
        target, = configuration["TestTargets"]
    else:
        name, = [key for key in data if key != "__xctestrun_metadata__"]
        if name != SUITE:
            raise ValueError
        target = data[name]
    environment = {key: os.environ[key] for key in FIELDS}
    require_target(target, environment)
    require_test_bundle(target, products)
    for key, name in [("UITargetAppPath", HOST), ("TestHostPath", f"{SUITE}-Runner")]:
        app = products / "Debug" / f"{name}.app"
        path = Path(target[key].replace("__TESTROOT__", str(products)))
        binary = app / "Contents/MacOS" / name
        if path not in (app, binary):
            raise Rejected("executable path")
        require_binary(app, name, IDENTIFIER if name == HOST else None)
    (root / "checks").mkdir(mode=0o700)
    with (root / "permit").open("x") as permit:
        json.dump(environment, permit)
    print("Unsigned fixture and runner paths matched, automatic capture disabled")


def require_result(nodes, summary):
    expected = {
        "result": "Passed", "totalTestCount": 1, "passedTests": 1, "failedTests": 0,
        "skippedTests": 0, "expectedFailures": 0,
    }
    if any(summary[key] != value for key, value in expected.items()) or summary.get("testFailures"):
        raise ValueError
    destination, = summary["devicesAndConfigurations"]
    for key in ("passedTests", "failedTests", "skippedTests", "expectedFailures"):
        if destination.get(key) != expected[key]:
            raise Rejected("destination totals")
    device = destination["device"]
    if device["platform"] != "macOS" or device["architecture"] != "arm64":
        raise Rejected("destination")
    for node in nodes:
        require_consistent_pass(node, SUITE)
    bundle, = [node for node in walk(nodes) if node["nodeType"].endswith("test bundle")]
    if bundle["nodeType"] != "UI test bundle" or bundle["name"] != SUITE or bundle["result"] != "Passed":
        raise ValueError
    case, = [node for node in walk(nodes) if node["nodeType"] == "Test Case"]
    if case["nodeIdentifier"] != CASE or case["result"] != "Passed" or case not in walk([bundle]):
        raise ValueError


def results(root, category):
    data = subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", category, "--path", root / "commands.xcresult",
    ], stderr=subprocess.PIPE, timeout=45)
    return json.loads(data)


def failure_kind(output):
    if re.search(r"execution time allowance|test (?:case )?timed out|exceeded .*time limit", output, re.I):
        return "timeout"
    if re.search(r"failed to (?:terminate|launch)|crashed|unexpectedly exited", output, re.I):
        return "process"
    if re.search(r"failed to synthesize|multiple matching elements|no matches found", output, re.I):
        return "input"
    if re.search(r"assertion failed|XCTAssert", output):
        return "assertion"
    return "other"


def verify(root, status):
    checks = root / "checks"
    if status != "0":
        log = root / "test.log"
        report_locations(log)
        code = status if status in ("65", "70", "124", "137", "143") else "other"
        print("Command test exit", code, failure_kind(log.read_text(errors="replace")))
    failure = root / "failure"
    if failure.exists():
        category = json.loads(failure.read_text())
        if category in (
            "identity", "focus", "control", "timeout", "window", "foreground",
            "receipt", "bounds", "ambiguous", "disabled", "hidden", "missing", "sheet", "name", "changed",
            "elapsed", "expired", "rowLabel", "rowBounds", "rowDuplicate", "rowContainer", "table", "hitPoint",
        ):
            print(f"Command input stopped at {category} check")
        stage = root / "stage"
        if stage.is_file() and not stage.is_symlink():
            name = json.loads(stage.read_text())
            if name in CHECKS:
                print(f"Command input stage {name}")
    if checks.is_symlink() or not checks.is_dir():
        raise Rejected("checkpoint directory")
    if not (checks / "terminated").is_file():
        print("Command teardown unconfirmed")
    if set(CHECKS) != {path.name for path in checks.iterdir()}:
        for name in CHECKS:
            if not (checks / name).exists():
                print(f"Missing walkthrough checkpoint {name}")
                break
        raise Rejected("checkpoint set")
    for marker in checks.iterdir():
        if marker.is_symlink() or not marker.is_file() or marker.stat().st_size:
            raise Rejected("checkpoint format")
    if status != "0" or failure.exists():
        print("Command checkpoints complete, execution failed")
        raise Rejected("UI execution")
    require_result(results(root, "tests")["testNodes"], results(root, "summary"))
    print(f"{CASE} passed 1/1 on macOS arm64, skipped 0")
    for name in CHECKS:
        print(f"Command check {name} passed")


if __name__ == "__main__":
    stage = "run directory"
    try:
        mode, argument = sys.argv[1:]
        root = Path(os.environ["RC_COMMAND_ROOT"])
        if root.resolve(strict=True) != root or root.parent != Path(os.environ["RUNNER_TEMP"]).resolve(strict=True):
            raise ValueError
        run = os.environ["GITHUB_RUN_ID"]
        attempt = os.environ["GITHUB_RUN_ATTEMPT"]
        if not re.fullmatch(rf"rc-commands\.{run}\.{attempt}\.[A-Za-z0-9]{{8}}", root.name):
            raise ValueError
        if mode == "authorize":
            stage = "generated test plan"
            authorize(root, Path(argument))
        elif mode == "verify":
            stage = "test result"
            verify(root, argument)
        elif mode == "build":
            stage = "fixture build"
            report_locations(root / "build.log")
            raise Rejected(stage)
        else:
            raise Rejected("mode")
    except Rejected as reason:
        sys.exit(f"Command walkthrough rejected at {reason}")
    except Exception:
        sys.exit(f"Command walkthrough rejected at {stage}")
