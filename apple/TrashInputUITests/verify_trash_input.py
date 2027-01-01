import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

from hosted_apple import require_consistent_pass, walk

HOST = "TrashInputHost"
SUITE = "TrashInputUITests"
CASE = f"{SUITE}/testStopDuringSecondRead()"
IDENTIFIER = "io.damao.realcoffee.dev.trash-input"
CHECKS = """
guarded bound filtered context selectionPrompt cancelled
itemMenu itemPrompt itemCancelled vaultMenu vaultPrompt vaultCancelled
sidebarMenu sidebarPrompt sidebarCancelled allPrompt
progress measured stopping finished dismissed terminated
""".split()
FIELDS = """
GITHUB_ACTIONS GITHUB_EVENT_NAME GITHUB_REPOSITORY GITHUB_JOB GITHUB_HEAD_REF GITHUB_BASE_REF
GITHUB_RUN_ID GITHUB_RUN_ATTEMPT GITHUB_SHA RUNNER_ENVIRONMENT RUNNER_OS RUNNER_ARCH RUNNER_TEMP
RC_TRASH_INPUT RC_TRASH_DESTINATION RC_TRASH_ROOT RC_TRASH_TREE RC_TRASH_BASE RC_TRASH_HEAD
""".split()


def require(condition, stage):
    if not condition:
        raise ValueError(stage)


def directory(env):
    root = Path(env["RC_TRASH_ROOT"])
    run = env["GITHUB_RUN_ID"]
    attempt = env["GITHUB_RUN_ATTEMPT"]
    require(re.fullmatch(r"[1-9][0-9]*", run) and re.fullmatch(r"[1-9][0-9]*", attempt), "identity")
    require(root.resolve(strict=True) == root and root.parent == Path(env["RUNNER_TEMP"]).resolve(strict=True), "path")
    require(root.is_dir() and root.stat().st_uid == os.getuid() and root.stat().st_mode & 0o777 == 0o700, "access")
    require(re.fullmatch(rf"rc-trash\.{run}\.{attempt}\.[A-Za-z0-9]{{8}}", root.name), "attempt")
    return root


def check_target(target, environment):
    require(target["BlueprintName"] == SUITE and target["IsUITestBundle"] is True, "suite")
    require(target.get("UseDestinationArtifacts", False) is False, "installed artifacts")
    require(not target.get("TestBundleDestinationRelativePath"), "substituted bundle")
    require(target.get("SystemAttachmentLifetime") == "keepNever", "attachments")
    require(target.get("PreferredScreenCaptureFormat") == "screenshots", "capture mode")
    require(not target.get("OnlyTestIdentifiers") and not target.get("SkipTestIdentifiers"), "selection")
    for key, value in environment.items():
        require(target["EnvironmentVariables"].get(key) == value, "environment")


def check_binary(path, expected, name, identifier):
    require(path == expected and path.resolve(strict=True) == path, "product path")
    binary = expected / "Contents/MacOS" / name
    require(binary.is_file() and binary.resolve(strict=True) == binary, "product executable")
    info = plistlib.loads((expected / "Contents/Info.plist").read_bytes())
    require(info["CFBundleExecutable"] == name, "executable name")
    if identifier:
        require(info["CFBundleIdentifier"] == identifier, "product identity")


def authorize(root, plan):
    products = root / "DerivedData/Build/Products"
    require(plan.resolve(strict=True) == plan and plan.parent == products and plan.suffix == ".xctestrun", "plan")
    data = plistlib.loads(plan.read_bytes())
    if "TestConfigurations" in data:
        configuration, = data["TestConfigurations"]
        require(configuration.get("IsEnabled", True) is True, "enabled test configuration")
        target, = configuration["TestTargets"]
    else:
        name, = [key for key in data if key != "__xctestrun_metadata__"]
        require(name == SUITE, "legacy target")
        target = data[name]
    permit = {key: os.environ[key] for key in FIELDS}
    check_target(target, permit)
    runner = f"{SUITE}-Runner"
    for key, name in (("UITargetAppPath", HOST), ("TestHostPath", runner)):
        expected = products / "Debug" / f"{name}.app"
        path = Path(target[key].replace("__TESTROOT__", str(products)))
        if path == expected / "Contents/MacOS" / name:
            path = expected
        check_binary(path, expected, name, IDENTIFIER if name == HOST else None)
    host = products / "Debug" / f"{runner}.app"
    plugin = host / "Contents/PlugIns" / f"{SUITE}.xctest"
    path = target["TestBundlePath"].replace("__TESTROOT__", str(products)).replace("__TESTHOST__", str(host))
    check_binary(Path(path), plugin, SUITE, f"{IDENTIFIER}.tests")
    (root / "checks").mkdir(mode=0o700)
    with (root / "permit").open("x") as output:
        json.dump(permit, output)
    print("Trash input plan and products verified")


def require_pass(nodes, summary):
    counts = {"totalTestCount": 1, "passedTests": 1, "failedTests": 0, "skippedTests": 0, "expectedFailures": 0}
    require(summary["result"] == "Passed" and not summary.get("testFailures"), "outcome")
    destination, = summary["devicesAndConfigurations"]
    for key, count in counts.items():
        require(summary[key] == count, "suite totals")
        if key != "totalTestCount":
            require(destination[key] == count, "destination totals")
    device = destination["device"]
    require(device["platform"] == "macOS" and device["architecture"] == "arm64", "destination")
    for node in nodes:
        require_consistent_pass(node, SUITE)
    bundle, = [node for node in walk(nodes) if node["nodeType"].endswith("test bundle")]
    case, = [node for node in walk(nodes) if node["nodeType"] == "Test Case"]
    require(bundle["nodeType"] == "UI test bundle" and bundle["name"] == SUITE, "UI bundle")
    require(bundle["result"] == "Passed" and case in walk([bundle]), "UI bundle result")
    require(case["nodeIdentifier"] == CASE and case["result"] == "Passed", "UI case")


def results(root, category):
    data = subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", category, "--path", root / "trash.xcresult",
    ], stderr=subprocess.PIPE, timeout=45)
    return json.loads(data)


def locations(log):
    names = (
        "TrashInputHost|TrashRun|TrashInputUITests|TestSupport|VaultMenuContext|VaultCommands|"
        "VaultTrashActions|VaultTrashDeletion|MainVaultView|TrashDeletion|VaultStore"
    )
    pattern = rf"(?<![\w.-])({names})\.swift:([1-9][0-9]{{0,4}})(?::[0-9]+)?: error:"
    found = re.findall(pattern, log.read_text(errors="replace"))
    for source, line in sorted(set(found))[:10]:
        print(f"Trash input diagnostic {source}.swift:{line}")


def verify(root, status):
    checks = root / "checks"
    if status != "0":
        locations(root / "test.log")
    failure = root / "failure"
    if failure.exists():
        category = json.loads(failure.read_text())
        if category in (
            "identity", "focus", "control", "timeout", "progress", "outcome",
            "ambiguous", "missing", "hidden", "disabled", "bounds", "changed",
            "rowMissing", "rowAmbiguous", "rowChanged", "rowLabel", "rowDisabled", "rowBounds",
            "tableMissing", "tableAmbiguous", "tableDisabled", "tableHidden", "tableChanged", "hitPoint",
        ):
            print(f"Trash input stopped at {category} check")
        barrier = root / "barrier"
        if category == "timeout" and barrier.is_file() and not barrier.is_symlink():
            name = json.loads(barrier.read_text())
            if name in (
                "foreground", "window", "mounted", "vault", "focus", "menu", "selection", "operation", "table", "rows", "hit",
            ):
                print(f"Trash input host waiting for {name}")
    require(checks.is_dir() and not checks.is_symlink(), "checkpoints")
    for name in CHECKS:
        marker = checks / name
        if marker.is_symlink() or not marker.is_file() or marker.stat().st_size:
            print(f"Missing or invalid trash input checkpoint {name}")
            raise ValueError
    require(len(list(checks.iterdir())) == len(CHECKS), "unexpected checkpoint")
    require(status == "0" and not failure.exists(), "execution")
    require_pass(results(root, "tests")["testNodes"], results(root, "summary"))
    print(f"{CASE} passed 1/1 on macOS arm64, skipped 0")
    for name in CHECKS:
        print(f"Trash input check {name} passed")


if __name__ == "__main__":
    stage = "directory"
    try:
        root = directory(os.environ)
        mode, argument = sys.argv[1:]
        if mode == "authorize":
            stage = "plan"
            authorize(root, Path(argument))
        elif mode == "verify":
            stage = "result"
            verify(root, argument)
        elif mode == "build":
            stage = "build"
            locations(root / "build.log")
            raise ValueError
        else:
            raise ValueError
    except Exception:
        sys.exit(f"Trash input rejected at {stage}")
