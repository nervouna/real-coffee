import json
import os
import re
import subprocess
import sys
from collections import Counter
from pathlib import Path

KIT_COMMAND = "swift test --package-path apple/Packages/RealCoffeeKit"
KIT_SKIP_REASONS = {
    "VaultStoreLiveTests": "Live vault configuration unavailable",
    "VaultStoreLiveWriteTests": "Live write configuration unavailable",
}
KIT_LIVE_CASES = {
    "VaultStoreLiveTests/signsInSyncsAndListsTheSeededLogin()",
    "VaultStoreLiveTests/wrongMasterPasswordFailsAndLeavesTheStoreSignedOut()",
    "VaultStoreLiveWriteTests/lockHidesItemsAndPasswordUnlockRestoresThem()",
    "VaultStoreLiveWriteTests/createdItemReachesTheServer()",
    "VaultStoreLiveWriteTests/signOutClearsTheStoreAndTheKeychain()",
}
KIT_PREFIX = r"[ \t]*(?:[^\w\s]\ufe0f?[ \t]+)?"
KIT_PASSED = r" passed after <?\d+(?:\.\d+)? seconds?\."
KIT_CONTRADICTION = re.compile(
    r"[✘✖]|\b(?:Test|Suite) .+ (?:failed|was cancelled|recorded (?:an issue|a known issue|a warning))\b"
)
KIT_METHOD_RESULT = re.compile(
    rf"{KIT_PREFIX}Test (\w+\((?:\w+:)*\))(?: with [1-9]\d* test cases?)?{KIT_PASSED}"
)
KIT_SUITE_RESULT = re.compile(rf"{KIT_PREFIX}Suite (\w+){KIT_PASSED}")
KIT_RUN_RESULT = re.compile(rf"{KIT_PREFIX}Test run with ([1-9]\d*) tests in [1-9]\d* suites{KIT_PASSED}")
KIT_SKIP = re.compile(rf"{KIT_PREFIX}(Test|Suite) (\w+(?:\(\))?) skipped\b(.*)")


def report(message):
    print(message, flush=True)
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as output:
        print(message, end="\n\n", file=output)
    if os.environ.get("REVIEW_DIR"):
        directory = Path(os.environ["REVIEW_DIR"])
        directory.mkdir(exist_ok=True)
        with (directory / "summary.txt").open("a") as output:
            print(message, file=output)


def git(*args):
    return subprocess.check_output(["git", *args], text=True, timeout=60).strip()


def require_current(expected, current):
    if not expected or current != expected:
        raise ValueError("Checkout no longer matches the current refs. New hosted evidence required.")


def require_remote_refs(expected):
    current = {}
    for line in git("ls-remote", "--refs", "origin", *expected).splitlines():
        sha, ref = line.split()
        if ref in current:
            raise ValueError("Duplicate remote ref")
        current[ref] = sha
    require_current(expected, current)


def revision():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    commit = git("rev-parse", "HEAD")
    tree = git("rev-parse", "HEAD^{tree}")
    if commit != os.environ["GITHUB_SHA"]:
        raise ValueError("Unexpected checkout")
    report(f"Run {os.environ['GITHUB_RUN_ID']} attempt {os.environ['GITHUB_RUN_ATTEMPT']} "
           f"on {os.environ['RUNNER_OS']} {os.environ['RUNNER_ARCH']}")
    report(f"Tested {os.environ['GITHUB_EVENT_NAME']} commit {commit} tree {tree}")
    if os.environ["GITHUB_EVENT_NAME"] == "push":
        main = "refs/heads/main"
        if event.get("ref") != main or os.environ.get("GITHUB_REF") != main:
            raise ValueError("Expected a push to main")
        require_current({main: event["after"]}, {main: commit})
        require_remote_refs({main: commit})
        return
    pr = event["pull_request"]
    head = pr["head"]["sha"]
    base = pr["base"]["sha"]
    report(f"PR head {head} base {base}")
    parents = git("cat-file", "-p", "HEAD").split("\n\n", 1)[0]
    if re.findall(r"^parent ([a-f0-9]{40})$", parents, re.M) != [base, head]:
        raise ValueError("Merge parents do not match the event")
    prefix = f"refs/pull/{event['number']}"
    expected = {
        f"{prefix}/head": head,
        f"{prefix}/merge": commit,
        f"refs/heads/{pr['base']['ref']}": base,
    }
    require_remote_refs(expected)


def counts(kind, output):
    if kind in ("python", "signatures"):
        executed = re.search(r"^Ran (\d+) tests? in ", output, re.M)
        total = int(executed[1]) if executed else 0
        omitted = re.search(r"^OK \(skipped=(\d+)\)", output, re.M)
        skipped = int(omitted[1]) if omitted else 0
        if kind == "signatures":
            names = re.findall(r"^(test_signature_\w+) \(.*RealSignatureTest.*\) \.\.\. ok$", output, re.M)
            if skipped or len(names) != total or total < 3:
                raise ValueError("Missing or skipped CryptoKit signature tests")
            for name in names:
                report(f"RealSignatureTest.{name} passed")
        passed = total - skipped
    elif kind == "rust":
        results = re.findall(r"test result: ok\. (\d+) passed; 0 failed; (\d+) ignored;", output)
        passed = sum(int(p) for p, _ in results)
        skipped = sum(int(s) for _, s in results)
    elif kind == "extension":
        passed = sum(map(int, re.findall(r"^(?:ℹ|#) pass (\d+)$", output, re.M)))
        skipped = sum(map(int, re.findall(r"^(?:ℹ|#) skipped (\d+)$", output, re.M)))
    elif kind == "kit":
        if not re.search(r"Test run with [1-9]\d* tests in \d+ suites passed", output):
            raise ValueError("Missing RealCoffeeKit Swift Testing result")
        passed = len(re.findall(r"Test (?!run with ).+ passed after ", output))
        skipped = len(re.findall(r"Test .+ skipped", output))
    else:
        raise ValueError("Unknown suite")
    if passed <= 0:
        raise ValueError(f"No {kind} tests passed")
    return passed, skipped


def log_cases(kind, output):
    if kind == "rust":
        for line in output.splitlines():
            target = re.search(r"Running .*?/([\w-]+)-[a-f0-9]+\)$", line)
            if target:
                print(f"Rust target {target[1]}")
            case = re.match(r"test ([\w:]+) \.\.\. (ok|ignored|FAILED)\b", line)
            if case:
                print(f"Rust {case[1]} {case[2]}")
    elif kind == "extension":
        titles = set()
        for path in Path("extension/tests").glob("*.test.ts"):
            titles.update(re.findall(r'\btest\(\s*"([^"\n]+)"', path.read_text()))
        for result, title in re.findall(r"^([✔✖﹣]) (.+) \([\d.]+ms\)", output, re.M):
            if title in titles:
                print(f"Extension {result} {title}")
    elif kind in ("python", "signatures"):
        for name, result in re.findall(r"^(test_\w+) \([\w.]+\) \.\.\. (\w+)", output, re.M):
            print(f"Python {name} {result}")
    if not re.search(r"error:|FAILED|✖|✘", output):
        return
    for file, line in re.findall(r'([\w.-]+\.(?:rs|swift|ts|py))(?::|", line )(\d+)', output):
        print(f"Diagnostic location {file}:{line}")


def require_rust_suites(output, workspace):
    required = {"rc_core"}
    if workspace:
        required.update({"rc_cli", "rc_ffi", "rc_wasm"})
    for section in re.split(r"^\s*Running ", output, flags=re.M):
        binary = re.match(r"unittests .*?/(\w+)-[a-f0-9]+\)", section)
        if binary and re.search(r"test result: ok\. [1-9]\d* passed;", section):
            required.discard(binary[1])
    if required:
        raise ValueError(f"Missing Rust suites: {sorted(required)}")


def require_kit_report(output, passed, skipped):
    expected = {}
    for case in KIT_LIVE_CASES:
        suite, method = case.split("/")
        expected[method] = suite
    started = re.findall(r"\bTest (\w+\(\)) started\.", output)
    if KIT_CONTRADICTION.search(output) or expected.keys() & set(started):
        raise ValueError("Contradictory RealCoffeeKit results")
    successes = []
    omitted = []
    skipped_suites = set()
    totals = []
    for line in output.split("\n"):
        if result := KIT_METHOD_RESULT.fullmatch(line):
            if result[1] in expected:
                raise ValueError("Contradictory RealCoffeeKit results")
            successes.append(result[1])
        elif result := KIT_RUN_RESULT.fullmatch(line):
            totals.append(result[1])
        elif result := KIT_SUITE_RESULT.fullmatch(line):
            if result[1] in KIT_SKIP_REASONS:
                raise ValueError("Contradictory RealCoffeeKit results")
        elif result := KIT_SKIP.fullmatch(line):
            kind, name, suffix = result.groups()
            if kind == "Test":
                if name not in expected:
                    raise ValueError("Unexpected RealCoffeeKit live skip")
                suite = expected[name]
                omitted.append(name)
            else:
                if name not in KIT_SKIP_REASONS or name in skipped_suites:
                    raise ValueError("Unexpected RealCoffeeKit suite skip")
                suite = name
                skipped_suites.add(name)
            if suffix not in (".", f': "{KIT_SKIP_REASONS[suite]}"'):
                raise ValueError("Unexpected RealCoffeeKit skip reason")
        elif re.search(r"\bTest run with\b|\b(?:Test|Suite) .+ (?:skipped|passed after)\b", line):
            raise ValueError("Ambiguous RealCoffeeKit Swift Testing record")
    if skipped != len(expected) or Counter(omitted) != Counter(expected.keys()):
        by_suite = Counter(expected[name] for name in omitted)
        read = by_suite["VaultStoreLiveTests"]
        write = by_suite["VaultStoreLiveWriteTests"]
        read_suite = int("VaultStoreLiveTests" in skipped_suites)
        write_suite = int("VaultStoreLiveWriteTests" in skipped_suites)
        raise ValueError(
            f"Unexpected RealCoffeeKit live skips (read={read} write={write} "
            f"read-suite={read_suite} write-suite={write_suite})"
        )
    if len(successes) != passed or totals != [str(passed + skipped)]:
        raise ValueError("Inconsistent RealCoffeeKit Swift Testing total")
    for method in successes:
        print(f"RealCoffeeKit {method} passed")
    for method in omitted:
        print(f"RealCoffeeKit {method} skipped")


def run_suite(kind, command):
    if kind == "kit":
        label = KIT_COMMAND if command == KIT_COMMAND.split() else "swift test"
        stderr = subprocess.PIPE
    else:
        label = " ".join(command)
        stderr = subprocess.STDOUT
    result = subprocess.run(command, stdout=subprocess.PIPE, stderr=stderr, text=True, errors="replace")
    output = result.stdout
    if kind == "kit":
        output += "\n" + result.stderr
    output = re.sub(r"\x1b\[[0-9;]*m", "", output)
    if kind != "kit":
        log_cases(kind, output)
    if result.returncode:
        report(f"{label} failed with exit {result.returncode}")
        return result.returncode
    if kind == "rust":
        require_rust_suites(output, "--workspace" in command)
    if kind == "wasm":
        report(f"{label} passed")
    else:
        passed, skipped = counts(kind, output)
        if kind == "kit":
            require_kit_report(output, passed, skipped)
        report(f"{label} passed {passed}, skipped {skipped}")
    return 0


if __name__ == "__main__":
    if sys.argv[1] == "revision":
        revision()
    else:
        sys.exit(run_suite(sys.argv[1], sys.argv[2:]))
