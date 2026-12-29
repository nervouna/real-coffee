import contextlib
import hashlib
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import sys
import tempfile
from pathlib import Path

import apple_live
import generator_widths as ios
import hosted
import hosted_apple


BRANCH = "546-ios-website-icons"
TABLET = "iPad Pro 13-inch (M5)"
TARGET = "RealCoffeeiOSTests"
CASE = "iOSWebsiteIconTests/testVaultwardenIconsInListAndDetail()"
DIAGNOSTIC_LIMIT = 16_000_000


def require(condition):
    if not condition or apple_live.cancel_signal is not None:
        raise apple_live.IsolationError


def devices():
    data = json.loads(ios.simctl("list", "-j", timeout=30), object_pairs_hook=ios.unique_fields)
    phone, _ = ios.selected_phones(data, False)
    runtime, = [r for r in data["runtimes"] if r["identifier"] == ios.RUNTIME]
    kind, = [entry for entry in runtime["supportedDeviceTypes"] if entry["name"] == TABLET]
    tablet, = [d for d in data["devices"][ios.RUNTIME] if d["name"] == TABLET and d["isAvailable"] is True]
    require(tablet["deviceTypeIdentifier"] == kind["identifier"])
    for device in (phone, tablet):
        identifier = device["udid"]
        ios.validate_phone(identifier)
        ios.mask_phone(identifier)
        require(device["state"] == "Shutdown")
        matches = [d for group in data["devices"].values() for d in group if d["udid"].lower() == identifier.lower()]
        require(len(matches) == 1)
    return phone, tablet


def export(result, output, device, model):
    print("Icon phase xcresult-destination")
    nodes = ios.verified_tests(result, device, model)
    print("Icon phase xcresult-case")
    for node in nodes:
        hosted_apple.require_consistent_pass(node, TARGET)
    bundle, = [n for n in ios.walk(nodes) if n["nodeType"] in ("Unit test bundle", "UI test bundle")]
    test, = [n for n in ios.walk(nodes) if n["nodeType"] == "Test Case"]
    require(bundle["name"] == TARGET and test in ios.walk([bundle]))
    require(test["nodeIdentifier"] == CASE and test["result"] == "Passed")
    hosted_apple.require_unit_success(bundle, [test], 1)
    directory = result.parent / "attachments"
    print("Icon phase attachment-export")
    subprocess.run([
        "xcrun", "xcresulttool", "export", "attachments", "--path", result,
        "--test-id", CASE, "--output-path", directory,
    ], capture_output=True, check=True, timeout=60)
    print("Icon phase attachment-manifest")
    entry, = json.loads((directory / "manifest.json").read_text(), object_pairs_hook=ios.unique_fields)
    require(entry["testIdentifier"] == CASE)
    files = entry["attachments"]
    form = "iphone" if model == ios.PRIMARY_MODEL else "ipad"
    for region in ("list", "detail"):
        print(f"Icon phase attachment-{region}")
        name = "website-icon-" + region
        item, = [f for f in files if f["suggestedHumanReadableName"].startswith(name)]
        suffix = item["suggestedHumanReadableName"].removeprefix(name)
        require(suffix in ("", ".png") or hosted_apple.XCODE_PNG_SUFFIX.fullmatch(suffix))
        filename = item["exportedFileName"]
        require(item["isAssociatedWithFailure"] is False and re.fullmatch(r"[\w-]+\.png", filename))
        require(sum(f["exportedFileName"].casefold() == filename.casefold() for f in files) == 1)
        source = directory / filename
        require(not source.is_symlink() and source.is_file() and 0 < source.stat().st_size <= 2_000_000)
        destination = output / f"{form}-{region}.png"
        print(f"Icon phase crop-{region}")
        subprocess.run([
            "swift", "scripts/website_icon_capture.swift", source, destination, form, region,
        ], capture_output=True, check=True, timeout=90)
        require(not destination.is_symlink() and destination.is_file() and 0 < destination.stat().st_size <= 2_000_000)
        hosted.report(f"Verified synthetic {form} {region} icon crop")


def diagnose_client(output):
    size = output.seek(0, os.SEEK_END)
    output.seek(max(0, size - DIAGNOSTIC_LIMIT))
    tail = output.read(DIAGNOSTIC_LIMIT)
    location = rb"\biOSWebsiteIconTests\.swift:([1-9][0-9]{0,2}):(?:[0-9]{1,4}:)? error:"
    lines = {int(match[1]) for match in re.finditer(location, tail)}
    if lines and re.search(location + rb"[^\r\n]{0,512}(?:\bXCT(?:Assert|Fail|Unwrap)| : failed - )", tail):
        print("Icon diagnostic fixture-assertion")
    for marker, label in (
        (b"xcodebuild: error:", "xcodebuild-error"),
        (b"** BUILD FAILED **", "build-failed"),
        (b"** TEST BUILD FAILED **", "test-build-failed"),
        (b"** TEST FAILED **", "test-failed"),
        (b"Test Suite 'iOSWebsiteIconTests' started", "fixture-started"),
        (b"Website icon fixture readiness", "readiness-started"),
        (b"Disposable icon readiness failed", "readiness-failed"),
        (b"Website icon fixture phase 1", "missing-lookup-started"),
        (b"Website icon fixture phase 2", "missing-lookup-verified"),
        (b"Missing disposable icon server", "fixture-configuration"),
        (b"Unexpected icon request", "unexpected-request"),
        (b"Missing live response", "missing-response"),
        (b"Unexpected icon response", "response-mismatch"),
        (b"Expected exactly one hit and one miss", "request-count"),
        (b"Unexpected website icon or fallback glyph in the real list", "list-glyph"),
        (b"Unexpected website icon or fallback glyph in the detail heading", "detail-glyph"),
        (b"Not a synthetic row or header", "crop-bounds"),
    ):
        if marker in tail:
            print(f"Icon diagnostic {label}")
    for line in sorted(lines)[:12]:
        print(f"Icon diagnostic at iOSWebsiteIconTests.swift:{line}")


def fixture_command(action, device):
    require(action in ("build-for-testing", "test-without-building"))
    command = ios.app_command("test", device, ios.DERIVED_DATA)
    require(command[:2] == ["xcodebuild", "test"])
    require(not any(str(arg).startswith(("-only-testing", "-skip-testing")) for arg in command))
    command[1] = action
    command.extend([
        "-configuration", "Debug", "-only-testing:" + TARGET + "/" + CASE.removesuffix("()"),
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG WEBSITE_ICON_REVIEW",
        "CODE_SIGNING_ALLOWED=NO",
    ])
    return command


def xcode_environment():
    return {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR")}


def run_xcode(command, root, env, *, pass_fds, failed, on_launch=None):
    phase = "build" if command[1] == "build-for-testing" else "client"
    print(f"Icon phase {phase}")
    with tempfile.TemporaryFile(dir=root) as output:
        with subprocess.Popen(
            command, env=env, pass_fds=pass_fds, start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
        ) as process:
            if on_launch is not None:
                try:
                    on_launch()
                except BaseException:
                    apple_live.drain_client(process)
                    raise
            code = apple_live.wait_client(process, failed)
        print(f"Icon {phase} exit {process.returncode} status {code}")
        if code:
            try:
                diagnose_client(output)
            except OSError:
                print("Icon diagnostic output-unavailable")
            raise SystemExit(code)


def build_fixture(device, root):
    command = fixture_command("build-for-testing", device)
    run_xcode(command, root, xcode_environment(), pass_fds=(), failed=None)


def run_case(server, device, result, digest):
    require(not server.stopping())
    command = fixture_command("test-without-building", device)
    command.extend(["-resultBundlePath", result])
    env = xcode_environment()
    env.update(TEST_RUNNER_RC_ICON_PORT=str(server.server_address[1]), TEST_RUNNER_RC_ICON_DIGEST=digest)
    with contextlib.ExitStack() as lifetime:
        def accept_requests():
            require(not server.stopping())
            lifetime.enter_context(apple_live.serving(server))

        try:
            run_xcode(
                command, result.parent, env, pass_fds=(server.fileno(),), failed=server.failed,
                on_launch=accept_requests,
            )
            require(server.child is not None and server.admitted.is_set() and not server.stopping())
            print("Icon phase gateway-health")
            apple_live.health(server)
            print("Icon final health verified")
        finally:
            server.closing.set()


@contextlib.contextmanager
def icon_server(binary, root):
    server = None
    try:
        print("Icon phase gateway-setup")
        with apple_live.instance(binary, root, on_demand=True) as server:
            yield server
            print("Icon phase gateway-cleanup")
    finally:
        if server is not None and server.failed.is_set():
            print(f"Icon gateway failure {server.failure_phase or 'shutdown'}")


@contextlib.contextmanager
def fixture_server(binary, root, icon):
    with icon_server(binary, root) as server, socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as reservation:
        print("Icon phase fixture-setup")
        host, port = server.server_address
        require(host == apple_live.HOST and 1024 <= port <= 65535)
        addresses = {entry[4][0] for entry in socket.getaddrinfo("localhost", port, type=socket.SOCK_STREAM)}
        require(host in addresses and addresses <= {host, "::1"})
        reservation.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        reservation.bind(("::1", port))
        cache = server.data / "icon_cache"
        cache.mkdir(mode=0o700, exist_ok=True)
        require(not cache.is_symlink() and cache.is_dir())
        with (cache / "hit.invalid.png").open("xb") as target:
            target.write(icon)
        require(not (cache / "miss.invalid.png").exists())
        yield server


def exercise(binary, device, output, icon):
    identifier = device["udid"]
    model = device["name"]
    hosted.report(f"Checking {model} on iOS {ios.IOS_VERSION}")
    with tempfile.TemporaryDirectory(dir=binary.parent) as temp:
        root = Path(temp)
        result = root / "icons.xcresult"
        with contextlib.ExitStack() as services:
            try:
                ios.simctl("bootstatus", identifier, "-b", timeout=ios.BOOT_TIMEOUT)
                if model == ios.PRIMARY_MODEL:
                    build_fixture(identifier, root)
                if apple_live.cancel_signal is not None:
                    raise SystemExit(128 + apple_live.cancel_signal)
                server = services.enter_context(fixture_server(binary, root, icon))
                run_case(server, identifier, result, hashlib.sha256(icon).hexdigest())
            finally:
                ios.simctl("shutdown", identifier, timeout=60)
        export(result, output, identifier, model)
    hosted.report(f"{CASE} passed 1/1 on {model}, hit, fallback and switch verified")


def main():
    binary = apple_live.hosted_binary()
    require(signal.getsignal(signal.SIGCHLD) == signal.SIG_DFL)
    require(os.environ["GITHUB_EVENT_NAME"] == "pull_request" and os.environ["GITHUB_HEAD_REF"] == BRANCH)
    require(os.environ["IOS_ICON_REVIEW"] == "enabled")
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes(), object_pairs_hook=ios.unique_fields)
    head = event["pull_request"]["head"]
    require(head["repo"]["full_name"] == apple_live.RUNNER["GITHUB_REPOSITORY"] and head["ref"] == BRANCH)
    require(event["pull_request"]["base"]["ref"] == "main")
    hosted.revision()
    for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, apple_live.interrupted)
    output = Path(os.environ["RUNNER_TEMP"]) / "ios-website-icons"
    output.mkdir(mode=0o700)
    icon = subprocess.check_output(["git", "show", "HEAD:extension/icons/icon-48.png"], timeout=30)
    require(icon.startswith(b"\x89PNG\r\n\x1a\n") and len(icon) <= 65_536)
    for device in devices():
        exercise(binary, device, output, icon)
    print("Icon phase evidence-inventory")
    require({f.name for f in output.iterdir()} == {"iphone-list.png", "iphone-detail.png", "ipad-list.png", "ipad-detail.png"})


if __name__ == "__main__":
    try:
        main()
    except (apple_live.IsolationError, http.client.HTTPException, *ios.EVIDENCE_ERRORS):
        sys.exit("Website icon fixture, isolation or evidence check failed")
