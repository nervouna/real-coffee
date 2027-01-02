import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path

import vw_docker

ROOT = Path(__file__).resolve().parents[1]
WORK = ROOT / ".local-test"
HARNESS = {
    "WorktreeDerivationTests": 6,
    "VaultwardenHarnessTests": 1,
    "DockerIsolationTests": 7,
    "ExtensionFixtureTests": 2,
    "LiveEvidenceTests": 3,
}
ICON_CASE = "test_internal_icon_hit_and_fallback_with_downloads_disabled"
CORE = (
    "pbkdf2_2fa_remember_refresh_crud_and_sync_contract",
    "argon2id_registration_sign_in_and_sync_roundtrip",
    "folder_changes_preserve_items_on_independent_readback",
)
TRASH = ("checked_trash_reconciles_two_clients_on_each_side_of_the_final_read",)
INTEROP = (
    "rc_core_writes_are_read_by_official_cli",
    "pbkdf2_account_reads_official_cli_items",
    "argon2id_account_reads_official_cli_items",
)
WASM = "extension WASM + StandaloneVault + VaultwardenHttpClient live Vaultwarden E2E"


def report(line):
    print(line, flush=True)
    with Path(os.environ["GITHUB_STEP_SUMMARY"]).open("a") as summary:
        print(line, end="\n\n", file=summary)


def git(*args):
    return subprocess.check_output(["git", *args], timeout=60, text=True).strip()


def revision():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    commit = git("rev-parse", "HEAD")
    tree = git("rev-parse", "HEAD^{tree}")
    report(f"Run {os.environ['GITHUB_RUN_ID']} attempt {os.environ['GITHUB_RUN_ATTEMPT']} "
           f"on {os.environ['RUNNER_OS']} {os.environ['RUNNER_ARCH']}")
    report(f"Tested {os.environ['GITHUB_EVENT_NAME']} commit {commit} tree {tree}")
    if commit != os.environ["GITHUB_SHA"] or git("status", "--porcelain"):
        raise RuntimeError("Unexpected checkout")
    if os.environ["GITHUB_EVENT_NAME"] == "push":
        if event["after"] != commit:
            raise RuntimeError("Unexpected push")
        return
    pr = event["pull_request"]
    head = pr["head"]["sha"]
    base = pr["base"]["sha"]
    report(f"PR head {head} base {base}")
    parents = git("cat-file", "-p", "HEAD").split("\n\n", 1)[0]
    if re.findall(r"^parent ([a-f0-9]{40})$", parents, re.M) != [base, head]:
        raise RuntimeError("Unexpected merge parents")
    prefix = f"refs/pull/{event['number']}"
    expected = {
        f"{prefix}/head": head,
        f"{prefix}/merge": commit,
        f"refs/heads/{pr['base']['ref']}": base,
    }
    current = {}
    for line in git("ls-remote", "--refs", "origin", *expected).splitlines():
        sha, ref = line.split()
        current[ref] = sha
    if current != expected:
        raise RuntimeError("Stale integration")


def job_dir(env):
    if WORK.is_symlink():
        raise RuntimeError("Invalid job root")
    return WORK / vw_docker.identifier(env["RC_VW_JOB"])


def scratch(env):
    return job_dir(env) / vw_docker.identifier(env["RC_VW_INSTANCE"])


def instance_env():
    with socket.socket() as server, socket.socket() as proxy:
        server.bind(("127.0.0.1", 0))
        proxy.bind(("127.0.0.1", 0))
        return dict(
            os.environ, RC_VW_BACKEND="docker", RC_VW_INSTANCE=uuid.uuid4().hex,
            RC_VW_PORT=str(server.getsockname()[1]), RC_INTEROP_PROXY_PORT=str(proxy.getsockname()[1]),
            NO_PROXY="127.0.0.1,localhost", PYTHON_COLORS="0", CARGO_TERM_COLOR="never",
        )


def require_no_default_profile():
    config = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
    if (config / "Bitwarden CLI").exists():
        raise RuntimeError("Unexpected default CLI profile")


def prepare():
    require_no_default_profile()
    report(f"Vaultwarden 1.37.5 {vw_docker.IMAGE}")
    vw_docker.docker("pull", vw_docker.IMAGE, timeout=300)
    job = uuid.uuid4().hex
    if vw_docker.containers(f"{vw_docker.JOB}={job}"):
        raise RuntimeError("Job already exists")
    print(f"::add-mask::{job}", flush=True)
    root = job_dir({"RC_VW_JOB": job})
    root.mkdir(parents=True, mode=0o700)
    try:
        with Path(os.environ["GITHUB_ENV"]).open("a") as env:
            print(f"RC_VW_JOB={job}", file=env)
    except BaseException:
        root.rmdir()
        raise


def cleanup():
    if "RC_VW_JOB" not in os.environ:
        return
    root = job_dir(os.environ)
    try:
        vw_docker.remove(f"{vw_docker.JOB}={root.name}")
    finally:
        shutil.rmtree(root)
    require_no_default_profile()
    report("Removed disposable server state and temporary directories. Default CLI profile absent.")


def report_icon_failure(output, source, emit):
    frames = re.findall(
        rf'^  File "[^"\r\n]*/test_vw_harness\.py", line ([1-9][0-9]{{0,3}}), in {ICON_CASE}$',
        output, re.M,
    )
    if len(frames) != 1:
        return
    number = int(frames[0])
    lines = source.splitlines()
    if number <= len(lines) and lines[number - 1].startswith("        "):
        method = next((s for s in reversed(lines[:number]) if s.startswith("    def ")), None)
        if method == f"    def {ICON_CASE}(self):":
            emit(f"Icon fixture failed at line {number}")


def harness_complete(output, emit):
    results = re.findall(
        r"^(test_\w+) \(test_vw_harness\.(\w+)\.\1\) \.\.\. (ok|ERROR|FAIL|skipped)", output, re.M
    )
    count = sum(HARNESS.values())
    complete = bool(re.search(rf"^Ran {count} tests in .+\n\nOK\s*\Z", output, re.M))
    source = Path(__file__).with_name("test_vw_harness.py").read_text()
    expected = re.findall(r"^    def (test_\w+)\(self\):", source, re.M)
    if sorted(expected) != sorted(name for name, _, _ in results):
        complete = False
    for suite, required in HARNESS.items():
        rows = [(name, result) for name, group, result in results if group == suite]
        passed = sum(result == "ok" for _, result in rows)
        if len(rows) != required or passed != required:
            complete = False
        emit(f"{suite} passed {passed}/{required}")
        for name, result in rows:
            if name in expected:
                emit(f"{suite}.{name} {result}")
            if suite == "DockerIsolationTests" and name == ICON_CASE and result in ("ERROR", "FAIL"):
                report_icon_failure(output, source, emit)
    return complete


def wasm_complete(output, emit):
    stages = ["WASM stage: reset", "WASM stage: build", "WASM stage: live", "WASM stage: complete"]
    rows = re.findall(
        r"^(?:WASM stage: .*|(?:not )?ok \d+\b.*|# (?:tests|pass|fail|cancelled|skipped|todo) \d+)$",
        output, re.M,
    )
    observed = [line for line in rows if line.startswith("WASM stage: ")]
    if observed and observed == stages[:len(observed)]:
        emit(stages[len(observed) - 1])
    else:
        emit("WASM stage evidence missing or invalid")
    return rows == [
        *stages[:3],
        f"ok 1 - {WASM}",
        "# tests 1", "# pass 1", "# fail 0", "# cancelled 0", "# skipped 0", "# todo 0",
        stages[-1],
    ]


def e2e_complete(output, emit):
    rust = re.findall(
        r"^test result: (ok|FAILED)\. (\d+) passed; (\d+) failed; (\d+) ignored; "
        r"(\d+) measured; (\d+) filtered out;", output, re.M
    )
    suites = (("vaultwarden_e2e", CORE), ("trash_e2e", TRASH), ("interop_e2e", INTEROP))
    complete = len(rust) == len(suites)
    for index, (suite, cases) in enumerate(suites):
        if index >= len(rust):
            emit(f"{suite} missing result")
            complete = False
            continue
        _, passed, failed, ignored, _, filtered = rust[index]
        emit(f"{suite} passed {passed}, failed {failed}, ignored {ignored}, filtered {filtered}")
        if rust[index] != ("ok", str(len(cases)), "0", "0", "0", "0"):
            complete = False
        for name in cases:
            rows = re.findall(rf"^test {name} \.\.\. (.*)$", output, re.M)
            if len(rows) != 1:
                emit(f"{suite}.{name} missing or duplicated")
                complete = False
            elif rows[0].startswith("ignored"):
                emit(f"{suite}.{name} ignored")
                complete = False
            elif rows[0].startswith("FAILED") or f"    {name}" in output.splitlines():
                emit(f"{suite}.{name} failed")
                complete = False
            else:
                emit(f"{suite}.{name} executed")
    if wasm_complete(output, emit):
        emit(f"{WASM} passed 1, skipped 0")
    else:
        emit("WASM missing or failed result")
        complete = False
    skipped = re.findall(r"\[interop ([^\]]+)\] SKIP ([^:\n]+)", output)
    unsupported = output.count("] UNSUPPORTED ")
    emit(f"CLI subchecks passed {output.count('] PASS ')}, failed {output.count('] FAIL ')}, "
         f"skipped {len(skipped)}, unsupported {unsupported}")
    if "] FAIL " in output:
        complete = False
    for account, case in skipped:
        if account not in ("pbkdf2", "argon2id") or case != "per-cipher key":
            complete = False
    if "Verified three isolated CLI profiles" not in output.splitlines():
        emit("Missing CLI profile evidence")
        complete = False
    return complete


def complete(suite, output, emit=lambda line: None):
    if suite == "harness":
        return harness_complete(output, emit)
    if suite == "e2e":
        return e2e_complete(output, emit)
    raise ValueError("Unknown live suite")


def run(suite, command):
    env = instance_env()
    root = job_dir(env)
    status = None
    try:
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            env.update(TMPDIR=tmp, npm_config_cache=f"{tmp}/npm")
            result = subprocess.run(
                command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                text=True, errors="replace", env=env,
            )
            status = result.returncode
        passed = complete(suite, result.stdout, report)
    except Exception:
        if status:
            return status
        raise
    if status:
        report(f"{suite} failed with exit {status}")
        return status
    if not passed:
        report(f"{suite} incomplete")
        return 1
    if suite == "e2e":
        cli = ROOT / "scripts/interop"
        pinned = json.loads((cli / "package.json").read_text())["dependencies"]["@bitwarden/cli"]
        installed = json.loads((cli / "node_modules/@bitwarden/cli/package.json").read_text())
        if not re.fullmatch(r"\d+\.\d+\.\d+", pinned) or pinned != installed["version"]:
            raise RuntimeError("Unexpected CLI version")
        report(f"Bitwarden CLI {pinned} used three isolated profiles")
    if any(root.iterdir()) or vw_docker.containers(f"{vw_docker.JOB}={root.name}"):
        raise RuntimeError("Harness left temporary state")
    require_no_default_profile()
    report(f"{suite} teardown verified")
    return 0


if __name__ == "__main__":
    action = sys.argv[1]
    if action == "revision":
        revision()
    elif action == "prepare":
        prepare()
    elif action == "cleanup":
        cleanup()
    elif action in ("harness", "e2e"):
        sys.exit(run(action, sys.argv[2:]))
    else:
        sys.exit(2)
