import hashlib
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import tempfile
from contextlib import ExitStack, contextmanager
from pathlib import Path
from typing import NamedTuple

import apple_live
import generator_widths as ios
import hosted
import hosted_apple


class Review(NamedTuple):
    branch: str
    flag: str
    target: str
    suite: str
    forms: tuple[str, ...]

    @property
    def case(self):
        return self.suite + "/testVaultwardenIconsInListAndDetail()"


IOS = Review("546-ios-website-icons", "IOS_ICON_REVIEW", "RealCoffeeiOSTests", "iOSWebsiteIconTests", ("iphone", "ipad"))
MAC = Review("547-mac-website-icons", "MAC_ICON_REVIEW", "RealCoffeeAppTests", "MacWebsiteIconTests", ("mac",))
REGIONS = ("list", "detail")
DIAGNOSTIC_LIMIT = 16_000_000
EVIDENCE_ERRORS = (apple_live.IsolationError, http.client.HTTPException, *ios.EVIDENCE_ERRORS)


def require(condition):
    if not condition or apple_live.cancel_signal is not None:
        raise apple_live.IsolationError


def require_request(review, event):
    require(review in (MAC, IOS))
    require(os.environ["GITHUB_EVENT_NAME"] == "pull_request" and os.environ[review.flag] == "enabled")
    require(os.environ["GITHUB_HEAD_REF"] == review.branch and os.environ["GITHUB_BASE_REF"] == "main")
    head = event["pull_request"]["head"]
    base = event["pull_request"]["base"]
    require(head["repo"]["full_name"] == base["repo"]["full_name"] == apple_live.RUNNER["GITHUB_REPOSITORY"])
    require(head["ref"] == review.branch and base["ref"] == "main")


def prepare(review):
    binary = apple_live.hosted_binary()
    require(signal.getsignal(signal.SIGCHLD) == signal.SIG_DFL)
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes(), object_pairs_hook=ios.unique_fields)
    require_request(review, event)
    hosted.revision()
    for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, apple_live.interrupted)
    directory = "ios-website-icons" if review == IOS else "mac-website-icons"
    output = Path(os.environ["RUNNER_TEMP"]) / directory
    output.mkdir(mode=0o700)
    icon = subprocess.check_output(["git", "show", "HEAD:extension/icons/icon-48.png"], stderr=subprocess.PIPE, timeout=30)
    require(icon.startswith(b"\x89PNG\r\n\x1a\n") and len(icon) <= 65_536)
    return binary, output, icon


@contextmanager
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


@contextmanager
def seeded_server(binary, root, icon):
    if apple_live.cancel_signal is not None:
        raise SystemExit(128 + apple_live.cancel_signal)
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


def diagnose_client(review, output):
    if review == IOS:
        missing_response = b"Missing live response"
        display_markers = (
            (b"Unexpected website icon or fallback glyph in the real list", "list-glyph"),
            (b"Unexpected website icon or fallback glyph in the detail heading", "detail-glyph"),
            (b"Not a synthetic row or header", "crop-bounds"),
        )
    elif review == MAC:
        missing_response = b"Missing live icon response"
        display_markers = (
            (b"Unexpected synthetic list", "synthetic-list"),
            (b"Unexpected list or detail website icon, glyph or layout", "glyph-or-layout"),
            (b"Unexpected synthetic crop size", "crop-bounds"),
        )
    else:
        return
    size = output.seek(0, os.SEEK_END)
    output.seek(max(0, size - DIAGNOSTIC_LIMIT))
    tail = output.read(DIAGNOSTIC_LIMIT)
    suite = review.suite.encode()
    location = rb"\b" + re.escape(suite) + rb"\.swift:([1-9][0-9]{0,2}):(?:[0-9]{1,4}:)? error:"
    lines = {int(match[1]) for match in re.finditer(location, tail)}
    if lines and re.search(location + rb"[^\r\n]{0,512}(?:\bXCT(?:Assert|Fail|Unwrap)| : failed - )", tail):
        print("Icon diagnostic fixture-assertion")
    for marker, label in (
        (b"xcodebuild: error:", "xcodebuild-error"),
        (b"** BUILD FAILED **", "build-failed"),
        (b"** TEST BUILD FAILED **", "test-build-failed"),
        (b"** TEST FAILED **", "test-failed"),
        (b"Test Suite '" + suite + b"' started", "fixture-started"),
        (b"Website icon fixture readiness", "readiness-started"),
        (b"Disposable icon readiness failed", "readiness-failed"),
        (b"Website icon fixture phase 1", "missing-lookup-started"),
        (b"Website icon fixture phase 2", "missing-lookup-verified"),
        (b"Missing disposable icon server", "fixture-configuration"),
        (b"Unexpected icon request", "unexpected-request"),
        (missing_response, "missing-response"),
        (b"Unexpected icon response", "response-mismatch"),
        (b"Expected exactly one hit and one miss", "request-count"),
        *display_markers,
    ):
        if marker in tail:
            print(f"Icon diagnostic {label}")
    for line in sorted(lines)[:12]:
        print(f"Icon diagnostic at {review.suite}.swift:{line}")


def fixture_command(review, action, base):
    require(review in (IOS, MAC))
    require(action in ("build-for-testing", "test-without-building"))
    command = base.copy()
    require(command[:2] == ["xcodebuild", "test"])
    require(not any(str(arg).startswith(("-only-testing", "-skip-testing")) for arg in command))
    command[1] = action
    condition = "WEBSITE_ICON_REVIEW" if review == IOS else "MAC_WEBSITE_ICON_REVIEW"
    command.extend([
        "-configuration", "Debug", "-only-testing:" + review.target + "/" + review.case.removesuffix("()"),
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG " + condition,
        "CODE_SIGNING_ALLOWED=NO",
    ])
    return command


def xcode_environment():
    return {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR")}


def run_xcode(review, command, root, env, *, pass_fds, failed, on_launch=None):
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
                diagnose_client(review, output)
            except OSError:
                print("Icon diagnostic output-unavailable")
            raise SystemExit(code)


def build_fixture(review, root, base):
    command = fixture_command(review, "build-for-testing", base)
    run_xcode(review, command, root, xcode_environment(), pass_fds=(), failed=None)


def run_case(review, server, result, icon, base):
    require(not server.stopping())
    command = fixture_command(review, "test-without-building", base)
    command.extend(["-resultBundlePath", result])
    env = xcode_environment()
    env.update(
        TEST_RUNNER_RC_ICON_PORT=str(server.server_address[1]),
        TEST_RUNNER_RC_ICON_DIGEST=hashlib.sha256(icon).hexdigest(),
    )
    with ExitStack() as lifetime:
        def accept_requests():
            require(not server.stopping())
            lifetime.enter_context(apple_live.serving(server))

        try:
            run_xcode(
                review, command, result.parent, env, pass_fds=(server.fileno(),), failed=server.failed,
                on_launch=accept_requests,
            )
            require(server.child is not None and server.admitted.is_set() and not server.stopping())
            print("Icon phase gateway-health")
            apple_live.health(server)
            print("Icon final health verified")
        finally:
            server.closing.set()


def verify_test(review, nodes):
    for node in nodes:
        hosted_apple.require_consistent_pass(node, review.target)
    bundle, = [n for n in ios.walk(nodes) if n["nodeType"] in ("Unit test bundle", "UI test bundle")]
    test, = [n for n in ios.walk(nodes) if n["nodeType"] == "Test Case"]
    require(bundle["name"] == review.target and test in ios.walk([bundle]))
    require(test["nodeIdentifier"] == review.case and test["result"] == "Passed")
    hosted_apple.require_unit_success(bundle, [test], 1)


def attachment(review, entry, region):
    require(region in REGIONS and entry["testIdentifier"] == review.case)
    files = entry["attachments"]
    name = "website-icon-" + region
    item, = [f for f in files if f["suggestedHumanReadableName"].startswith(name)]
    suffix = item["suggestedHumanReadableName"].removeprefix(name)
    require(suffix in ("", ".png") or hosted_apple.XCODE_PNG_SUFFIX.fullmatch(suffix))
    filename = item["exportedFileName"]
    require(item["isAssociatedWithFailure"] is False and re.fullmatch(r"[\w-]+\.png", filename))
    require(sum(f["exportedFileName"].casefold() == filename.casefold() for f in files) == 1)
    return filename


def require_file(path):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= 2_000_000)


def export(review, result, output, nodes, form):
    require(form in review.forms)
    print("Icon phase xcresult-case")
    verify_test(review, nodes)
    directory = result.parent / "attachments"
    print("Icon phase attachment-export")
    subprocess.run([
        "xcrun", "xcresulttool", "export", "attachments", "--path", result,
        "--test-id", review.case, "--output-path", directory,
    ], capture_output=True, check=True, timeout=60)
    print("Icon phase attachment-manifest")
    manifest = directory / "manifest.json"
    require(not directory.is_symlink() and not manifest.is_symlink() and manifest.is_file())
    entry, = json.loads(manifest.read_text(), object_pairs_hook=ios.unique_fields)
    for region in REGIONS:
        print(f"Icon phase attachment-{region}")
        source = directory / attachment(review, entry, region)
        require_file(source)
        destination = output / f"{form}-{region}.png"
        require(not destination.is_symlink() and not destination.exists())
        print(f"Icon phase crop-{region}")
        subprocess.run([
            "swift", "scripts/website_icon_capture.swift", source, destination, form, region,
        ], capture_output=True, check=True, timeout=90)
        require_file(destination)
        hosted.report(f"Verified synthetic {form} {region} icon crop")


def verify_output(review, output):
    print("Icon phase evidence-inventory")
    require(not output.is_symlink() and output.is_dir())
    expected = set()
    for form in review.forms:
        expected.update(f"{form}-{region}.png" for region in REGIONS)
    require({f.name for f in output.iterdir()} == expected)
    for name in expected:
        require_file(output / name)
