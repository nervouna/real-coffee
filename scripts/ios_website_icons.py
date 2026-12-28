import hashlib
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
    nodes = ios.verified_tests(result, device, model)
    for node in nodes:
        hosted_apple.require_consistent_pass(node, TARGET)
    bundle, = [n for n in ios.walk(nodes) if n["nodeType"] in ("Unit test bundle", "UI test bundle")]
    test, = [n for n in ios.walk(nodes) if n["nodeType"] == "Test Case"]
    require(bundle["name"] == TARGET and test in ios.walk([bundle]))
    require(test["nodeIdentifier"] == CASE and test["result"] == "Passed")
    hosted_apple.require_unit_success(bundle, [test], 1)
    directory = result.parent / "attachments"
    subprocess.run([
        "xcrun", "xcresulttool", "export", "attachments", "--path", result,
        "--test-id", CASE, "--output-path", directory,
    ], capture_output=True, check=True, timeout=60)
    entry, = json.loads((directory / "manifest.json").read_text(), object_pairs_hook=ios.unique_fields)
    require(entry["testIdentifier"] == CASE)
    files = entry["attachments"]
    form = "iphone" if model == ios.PRIMARY_MODEL else "ipad"
    for region in ("list", "detail"):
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
        subprocess.run([
            "swift", "scripts/website_icon_capture.swift", source, destination, form, region,
        ], capture_output=True, check=True, timeout=90)
        require(not destination.is_symlink() and destination.is_file() and 0 < destination.stat().st_size <= 2_000_000)
        hosted.report(f"Verified synthetic {form} {region} icon crop")


def run_case(server, device, result, digest):
    require(not server.stopping())
    command = ios.app_command("test", device, ios.DERIVED_DATA)
    command.extend([
        "-configuration", "Debug", "-only-testing:" + TARGET + "/" + CASE.removesuffix("()"),
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG WEBSITE_ICON_REVIEW",
        "CODE_SIGNING_ALLOWED=NO", "-resultBundlePath", result,
    ])
    env = {k: os.environ[k] for k in ("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR")}
    env.update(TEST_RUNNER_RC_ICON_PORT=str(server.server_address[1]), TEST_RUNNER_RC_ICON_DIGEST=digest)
    with tempfile.TemporaryFile(dir=result.parent) as output:
        with subprocess.Popen(
            command, env=env, pass_fds=(server.fileno(),), start_new_session=True,
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
        ) as process:
            code = apple_live.wait_client(process, server.failed)
        if code:
            output.seek(0)
            lines = re.findall(rb"iOSWebsiteIconTests\.swift:(\d{1,5}):", output.read(16_000_000))
            for line in sorted(set(lines))[:12]:
                print(f"Icon diagnostic at iOSWebsiteIconTests.swift:{int(line)}")
            raise SystemExit(code)
    require(not server.stopping())


def exercise(binary, device, output, icon):
    identifier = device["udid"]
    model = device["name"]
    hosted.report(f"Checking {model} on iOS {ios.IOS_VERSION}")
    with tempfile.TemporaryDirectory(dir=binary.parent) as temp:
        root = Path(temp)
        result = root / "icons.xcresult"
        with apple_live.instance(binary, root) as server, socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as reservation:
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
            try:
                ios.simctl("bootstatus", identifier, "-b", timeout=ios.BOOT_TIMEOUT)
                run_case(server, identifier, result, hashlib.sha256(icon).hexdigest())
                apple_live.health(server)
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
    require({f.name for f in output.iterdir()} == {"iphone-list.png", "iphone-detail.png", "ipad-list.png", "ipad-detail.png"})


if __name__ == "__main__":
    try:
        main()
    except (apple_live.IsolationError, *ios.EVIDENCE_ERRORS):
        sys.exit("Website icon fixture, isolation or evidence check failed")
