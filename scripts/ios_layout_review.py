import hashlib
import json
import os
import re
import signal
import struct
import subprocess
import sys
import tempfile
import zlib
from contextlib import contextmanager
from pathlib import Path
from uuid import UUID, uuid4

import generator_widths as ios
import hosted
import hosted_apple
import ios_website_icons as simulators
from website_icons import EVIDENCE_ERRORS


REPOSITORY = "nervouna/real-coffee"
BRANCH = "733-ios-layout-review"
JOB = "ios-layout-review"
TARGET = "LayoutReviewTests"
CASE = "iOSLayoutReviewTests/testSyntheticLayouts()"
PNG = b"\x89PNG\r\n\x1a\n"
MAX_BYTES = 4_000_000
POSITION = (
    rb"(?:light|dark) (?:(?:startup|privacy|sign-in|(?:close-)?two-step|lock|vault|watchtower) none|"
    rb"(?:close-)?(?:detail|editor) (?:login|api|note|card|identity|ssh)|(?:close-)?large-type note|"
    rb"settings (?:checking|enabled|disabled|unavailable))"
)
CHECKPOINT = re.compile(
    rb"Layout checkpoint: (run (?:destination|fixture|attachments|receipt)|" + POSITION +
    rb" (?:present|sample|navigation|body|accessibility|validate|render|crop|compute|recognize|reading|recorded|teardown))\r?$",
    re.MULTILINE,
)


def require(condition):
    if not condition:
        raise ValueError("Invalid layout evidence")


def binding(env, event, tree):
    pr = event["pull_request"]
    head, base = pr["head"], pr["base"]
    require(head["repo"]["full_name"] == base["repo"]["full_name"] == REPOSITORY)
    require(head["ref"] == BRANCH and base["ref"] == "main")
    require(type(event["number"]) is int and event["number"] == pr["number"] > 0)
    ref = f"refs/pull/{event['number']}/merge"
    expected = {
        "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64",
        "GITHUB_ACTIONS": "true", "GITHUB_JOB": JOB, "GITHUB_REPOSITORY": REPOSITORY,
        "GITHUB_EVENT_NAME": "pull_request", "GITHUB_HEAD_REF": BRANCH, "GITHUB_BASE_REF": "main",
        "GITHUB_REF": ref, "GITHUB_WORKFLOW_REF": f"{REPOSITORY}/.github/workflows/{JOB}.yml@{ref}",
        "GITHUB_WORKFLOW_SHA": env["GITHUB_SHA"],
    }
    require(all(env.get(key) == value for key, value in expected.items()))
    commits = [head["sha"], base["sha"], env["GITHUB_SHA"]]
    require(all(re.fullmatch("[a-f0-9]{40}", value) for value in [*commits, tree]))
    run = [env["GITHUB_RUN_ID"], env["GITHUB_RUN_ATTEMPT"]]
    require(all(re.fullmatch("[1-9][0-9]{0,19}", value) for value in run))
    require(env["RC_LAYOUT_REQUEST"] == "/".join([*commits, *run]))
    return "/".join([JOB, BRANCH, "main", *commits, *run, tree])


def integration():
    require(sys.platform == "darwin" and not os.environ.get("REVIEW_DIR"))
    require(Path.cwd() == hosted_apple.ROOT == Path(os.environ["GITHUB_WORKSPACE"]).resolve())
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_bytes(), object_pairs_hook=ios.unique_fields)
    context = binding(os.environ, event, hosted.git("rev-parse", "HEAD^{tree}"))
    hosted.revision()
    require(not hosted.git("status", "--porcelain"))
    return context


def inventory(form):
    require(form in ("iphone", "ipad"))
    screens = ["sign-in", "two-step", "lock", "privacy", "startup", "large-type", "vault", "watchtower"]
    for kind in ("login", "api", "note", "card", "identity", "ssh"):
        screens.extend(["detail-" + kind, "editor-" + kind])
    screens.extend(["settings-checking", "settings-enabled", "settings-disabled", "settings-unavailable"])
    if form == "iphone":
        screens.append("settings-top")
    return {f"{form}-{style}-{screen}" for style in ("light", "dark") for screen in screens}


def verify_case(nodes):
    root, = nodes
    hosted_apple.require_consistent_pass(root, TARGET)
    bundle, = [n for n in ios.walk(nodes) if n["nodeType"] in ("Unit test bundle", "UI test bundle")]
    test, = [n for n in ios.walk(nodes) if n["nodeType"] == "Test Case"]
    require(bundle["name"] == TARGET and test in ios.walk([bundle]))
    require(test["nodeIdentifier"] == CASE and test["result"] == "Passed")
    require(not test.get("children"))
    hosted_apple.require_unit_success(bundle, [test], 1)


def verify_receipt(report, context, images):
    require(report["testIdentifier"] == CASE)
    run = report["testRuns"]
    if isinstance(run, list):
        run, = run
    require(run.get("testIdentifier", CASE) == CASE and isinstance(run["activities"], list))
    pending = list(run["activities"])
    receipts = []
    while pending:
        activity = pending.pop()
        require(activity.get("testIdentifier", CASE) == CASE and isinstance(activity["title"], str))
        children = activity.get("childActivities", [])
        require(isinstance(children, list))
        pending.extend(children)
        if activity["title"].startswith("Synthetic layouts"):
            receipts.append(activity["title"])
    digest = hashlib.sha256((context + "\n").encode())
    for name in sorted(images):
        digest.update((name + "\n").encode())
        digest.update(hashlib.sha256(images[name]).digest())
    require(receipts == ["Synthetic layouts " + digest.hexdigest()])


def read_file(path):
    require(not path.is_symlink() and path.is_file())
    info = path.stat()
    require(info.st_nlink == 1 and 0 < info.st_size <= MAX_BYTES)
    with path.open("rb") as stream:
        require(os.path.samestat(info, os.fstat(stream.fileno())))
        data = stream.read(MAX_BYTES + 1)
    require(len(data) == info.st_size)
    return data


def read_images(directory, form):
    require(not directory.is_symlink() and directory.is_dir())
    entry, = json.loads(read_file(directory / "manifest.json"), object_pairs_hook=ios.unique_fields)
    require(entry["testIdentifier"] == CASE)
    names = inventory(form)
    require(len(entry["attachments"]) == len(names))
    images = {}
    files = {"manifest.json"}
    for attachment in entry["attachments"]:
        label = attachment["suggestedHumanReadableName"]
        prefix = re.match("[a-z-]+", label)
        require(prefix)
        name = prefix[0]
        require(name in names and name not in images)
        suffix = label[len(name):]
        require(suffix in ("", ".png") or hosted_apple.XCODE_PNG_SUFFIX.fullmatch(suffix))
        filename = attachment["exportedFileName"]
        require(attachment["isAssociatedWithFailure"] is False and re.fullmatch("[a-zA-Z0-9_-]{1,240}[.]png", filename))
        require(filename.casefold() not in {path.casefold() for path in files})
        files.add(filename)
        images[name] = read_file(directory / filename)
    require({item.name for item in directory.iterdir()} == files)
    require(len(set(images.values())) == len(names))
    return images


def check_size(name, width, height):
    form, _, screen = name.split("-", 2)
    require(name in inventory(form))
    sheet = screen.startswith("editor-") or screen == "two-step"
    if form == "iphone":
        if sheet:
            require(1050 <= width <= 1206 and 1650 <= height <= 2490)
        else:
            require(width == 1206 and 2190 <= height <= 2490)
    elif sheet:
        require(900 <= width <= 1800 and 1000 <= height <= 2500 and height > width)
    else:
        require(width == 2064 and 2460 <= height <= 2730)


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def encode(name, width, height, pixels):
    stride = width * 4
    require(len(pixels) == stride * height and pixels[3::4].count(b"\xff") == width * height)
    form, style, screen = name.split("-", 2)
    require(name in inventory(form))
    samples = pixels[1::32]
    light = style == "light"
    background = sum(value >= 192 for value in samples) if light else sum(value <= 80 for value in samples)
    require(background > len(samples) * 0.6)
    top = min(height // 4, 150 if form == "iphone" else 100)
    regions = [(0, width)]
    if form == "ipad" and (screen == "vault" or screen.startswith("detail-")):
        regions = [(0, width // 3), (width // 2, width)]
    for left, right in regions:
        body = b"".join(
            pixels[y * stride + left * 4 + 1:y * stride + right * 4:32] for y in range(top, height, 3)
        )
        foreground = sum(value < 165 for value in body) if light else sum(value > 100 for value in body)
        require(foreground >= 40)
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    rows = b"".join(b"\0" + pixels[start:start + stride] for start in range(0, len(pixels), stride))
    return PNG + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def verify_column(name, width, height, pixels, seen):
    form, style, screen = name.split("-", 2)
    if form != "ipad" or not (screen == "vault" or screen.startswith("detail-")):
        return
    stride = width * 4
    region = b"".join(
        pixels[y * stride + width // 2 * 4 + 1:(y + 1) * stride:4]
        for y in range(height // 20, height // 4)
    )
    if style == "light":
        foreground = bytes(value < 165 for value in region)
    else:
        foreground = bytes(value > 100 for value in region)
    if screen != "vault":
        require(sum(foreground) >= 40)
    signature = style, hashlib.sha256(foreground).digest()
    require(signature not in seen)
    seen.add(signature)


def reencode(decoder, name, data, columns):
    require(0 < len(data) <= MAX_BYTES)
    require(data.startswith(PNG + b"\0\0\0\rIHDR") and data.endswith(chunk(b"IEND", b"")))
    width, height = struct.unpack(">II", data[16:24])
    check_size(name, width, height)
    pixels = subprocess.run(
        [decoder, str(width), str(height)], input=data, check=True, capture_output=True, timeout=20,
    ).stdout
    image = encode(name, width, height, pixels)
    verify_column(name, width, height, pixels, columns)
    require(0 < len(image) <= MAX_BYTES)
    print(f"Verified {name} {width}x{height}")
    return image


def verify_output(output, receipts):
    names = {name + ".png" for name in inventory("iphone") | inventory("ipad")}
    require(not output.is_symlink() and output.is_dir())
    require({item.name for item in output.iterdir()} == names == receipts.keys())
    require(len(set(receipts.values())) == len(names))
    for name in names:
        require(hashlib.sha256(read_file(output / name)).digest() == receipts[name])


def destinations():
    models = (ios.PRIMARY_MODEL, simulators.TABLET)
    selected = []
    for model, device in zip(models, simulators.devices(), strict=True):
        require(device["name"] == model and device["state"] == "Shutdown" and device["isAvailable"] is True)
        selected.append({
            "udid": device["udid"], "name": model, "runtime": ios.RUNTIME,
            "deviceTypeIdentifier": device["deviceTypeIdentifier"],
        })
    return selected


@contextmanager
def booted(identifier):
    ios.validate_phone(identifier)
    try:
        ios.simctl("bootstatus", identifier, "-b", timeout=ios.BOOT_TIMEOUT)
        yield
    finally:
        ios.simctl("shutdown", identifier, timeout=60)


def layout_invocation(identifier, result, context, derived):
    ios.validate_phone(identifier)
    job, branch, base, head_sha, base_sha, merge_sha, run_id, attempt, tree, form, device, nonce = context.split("/")
    require((job, branch, base) == (JOB, BRANCH, "main"))
    require(all(re.fullmatch("[a-f0-9]{40}", value) for value in (head_sha, base_sha, merge_sha, tree)))
    require(all(re.fullmatch("[1-9][0-9]{0,19}", value) for value in (run_id, attempt)))
    require(form in ("iphone", "ipad") and device == identifier)
    session = UUID(nonce)
    require(session.version == 4 and str(session) == nonce and session != UUID(identifier))
    stamp = hashlib.sha256(context.encode()).hexdigest()
    command = ios.app_command("test", identifier, derived)
    require(command.count("-project") == command.count("-scheme") == 1)
    require(not any(str(arg).startswith(("-only-testing", "-skip-testing")) for arg in command))
    command[command.index("-project") + 1] = "apple/LayoutReview.xcodeproj"
    command[command.index("-scheme") + 1] = "LayoutReview"
    command.extend([
        "-configuration", "Debug", "-only-testing:" + TARGET + "/" + CASE.removesuffix("()"),
        "RC_LAYOUT_CONTEXT_SHA256=" + stamp, "CODE_SIGNING_ALLOWED=NO", "-resultBundlePath", result,
    ])
    env = ios.identity_environment(ios.selected_developer())
    env["TEST_RUNNER_RC_LAYOUT_CONTEXT"] = context
    return command, env


def failure_messages(result):
    if result.is_symlink() or not result.is_dir():
        return b""
    try:
        data = subprocess.check_output([
            "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result,
        ], stderr=subprocess.PIPE, timeout=10)
        require(len(data) <= MAX_BYTES)
        report = json.loads(data, object_pairs_hook=ios.unique_fields)
        messages = [node["name"] for node in ios.walk(report["testNodes"]) if node["nodeType"] == "Failure Message"]
        return "\n".join(messages).encode()
    except InterruptedError:
        raise
    except EVIDENCE_ERRORS:
        return b""


def failure_kind(details):
    for pattern, kind in (
        (rb"\b(execution time allowance|timed out|time limit exceeded|exceeded (the )?time limit)\b", "timeout"),
        (rb"\b(crashed|uncaught exception|fatal error|segmentation fault|SIGABRT|SIGSEGV|SIGTRAP|SIGBUS|SIGILL|"
         rb"EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION|EXC_BREAKPOINT|EXC_CRASH)\b", "crash"),
        (rb"\b(killed by|terminated by signal|SIGKILL|SIGTERM|terminated due to memory)\b", "terminated"),
        (rb"\b(XCTAssert\w*|XCTFail|XCTUnwrap|assertion failed|Layout stage: \w+)\b", "assertion"),
        (rb"\b(unexpected exit|exited unexpectedly|runner exited|lost connection|disconnected|connection interrupted)\b",
         "interrupted"),
    ):
        if re.search(pattern, details, re.IGNORECASE):
            return kind
    return None


def diagnose_exit(code, output, result):
    if code is None:
        print("Layout process: interrupted")
    elif code == 124:
        print("Layout process: deadline")
    elif code < 0 or any(code in (128 + sig, 256 - sig) for sig in signal.valid_signals()):
        print("Layout process: signal")
    else:
        print("Layout process: failed")
        details = output.rpartition(b"Test Suite 'iOSLayoutReviewTests' started")[2]
        kind = failure_kind(details)
        if kind in (None, "interrupted"):
            kind = failure_kind(failure_messages(result)) or kind
        print("Layout failure: " + (kind or "unknown"))


def diagnose(output):
    for marker, category in (
        (b"xcodebuild: error:", "xcodebuild"),
        (b"** BUILD FAILED **", "build"),
        (b"** TEST BUILD FAILED **", "test-build"),
        (b"** TEST FAILED **", "test-failed"),
        (b"Test Suite 'iOSLayoutReviewTests' started", "fixture-started"),
    ):
        if marker in output:
            print("Layout stage: " + category)
    stages = re.findall(
        rb"Layout stage: (test|fixture|host|bundle|context|session|destination|scene|state|geometry|render|"
        rb"transition|list|selection|detail|viewport|content|overlap|inset|unstable|split|collapsed|column|scroll|"
        rb"frameWidth|frameHeight|rawHeight|missingBody|bodyWidth|bodyHeight|visibleHeight|visibleWidth|"
        rb"transformedHeight|viewportHeight|viewportWidth|clippedHeight|clippedWidth|"
        rb"headingMissing|headingMismatch|headingClipped|extentMismatch|ambiguous|titleRegion|recognition|"
        rb"emptyReading|ambiguousReading|incorrectReading|hierarchy|responders|accessibility|crop|compute)\r?$",
        output, re.MULTILINE,
    )
    for stage in sorted(set(stages)):
        print("Layout stage: " + stage.decode("ascii"))
    evidence = re.findall(
        rb"Layout evidence: (backing|bodySafe|bodyMargins|columnMargins|underlay|aligned|unaligned|"
        rb"header|navigation|noTitle|pendingReading|readTitle)\r?$",
        output, re.MULTILINE,
    )
    for observation in sorted(set(evidence)):
        print("Layout evidence: " + observation.decode("ascii"))
    positions = re.findall(rb"Layout position: (" + POSITION + rb")\r?$", output, re.MULTILINE)
    for position in sorted(set(positions))[:4]:
        print("Layout position: " + position.decode("ascii"))
    checkpoints = CHECKPOINT.findall(output)
    if checkpoints:
        print("Layout checkpoint: " + checkpoints[-1].decode("ascii"))
    locations = re.findall(rb"(iOSLayoutReviewTests|LayoutReviewHost)\.swift:(\d{1,5}):", output)
    for source, line in sorted(set(locations))[:12]:
        print(f"Layout diagnostic at {source.decode('ascii')}.swift:{int(line)}")


def exercise(identifier, result, context, derived):
    command, env = layout_invocation(identifier, result, context, derived)
    with tempfile.TemporaryFile(dir=result.parent) as console, booted(identifier):
        with subprocess.Popen(
            ["scripts/deadline", "1080", "--", *command], env=env, stdin=subprocess.DEVNULL,
            stdout=console, stderr=subprocess.STDOUT,
        ) as process:
            code = None
            try:
                code = process.wait()
            finally:
                if process.poll() is None:
                    process.terminate()
                    process.wait(timeout=30)
                if code != 0:
                    console.seek(max(0, console.tell() - 16_000_000))
                    output = console.read(16_000_000)
                    diagnose(output)
                    diagnose_exit(code, output, result)
        if code:
            raise ValueError("Layout test failed")


def collect(result, device, context, form):
    expected = {"iphone": ios.PRIMARY_MODEL, "ipad": simulators.TABLET}
    require(form in expected and device["name"] == expected[form])
    signal.alarm(60)
    try:
        verify_case(ios.verified_tests(result, device["udid"], device["name"]))
    finally:
        signal.alarm(0)
    activities = subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "activities", "--path", result, "--test-id", CASE,
    ], stderr=subprocess.PIPE, timeout=60)
    require(len(activities) <= 4_000_000)
    report = json.loads(activities, object_pairs_hook=ios.unique_fields)
    directory = result.parent / "attachments"
    subprocess.run([
        "xcrun", "xcresulttool", "export", "attachments", "--path", result,
        "--test-id", CASE, "--output-path", directory,
    ], capture_output=True, check=True, timeout=120)
    images = read_images(directory, form)
    verify_receipt(report, context, images)
    return images


def interrupted(signum, frame):
    raise InterruptedError


def run():
    initial = integration()
    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM, signal.SIGALRM):
        signal.signal(sig, interrupted)
    temp = Path(os.environ["RUNNER_TEMP"])
    require(temp.is_absolute() and temp.is_dir())
    output = temp / f"{JOB}-{os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}"
    receipts = {}
    with tempfile.TemporaryDirectory(dir=temp) as workspace:
        root = Path(workspace)
        staging = root / "verified"
        staging.mkdir(mode=0o700)
        decoder = root / "decode"
        subprocess.run([
            "xcrun", "swiftc", "-O", "scripts/ios_layout_capture.swift", "-o", decoder,
        ], check=True, capture_output=True, timeout=120)
        devices = destinations()
        for form, device in zip(("iphone", "ipad"), devices, strict=True):
            require(integration() == initial)
            context = f"{initial}/{form}/{device['udid']}/{uuid4()}"
            hosted.report(f"Reviewing {form} on iOS {ios.IOS_VERSION}")
            with tempfile.TemporaryDirectory(dir=root) as directory:
                result = Path(directory) / "review.xcresult"
                require(destinations() == devices)
                try:
                    exercise(device["udid"], result, context, root / "DerivedData")
                finally:
                    require(destinations() == devices)
                images = collect(result, device, context, form)
                columns = set()
                for name in sorted(images):
                    try:
                        png = reencode(decoder, name, images[name], columns)
                    except EVIDENCE_ERRORS:
                        print(f"Rejected image for {name}")
                        raise
                    filename = name + ".png"
                    with (staging / filename).open("xb") as target:
                        target.write(png)
                    receipts[filename] = hashlib.sha256(png).digest()
                require(len(columns) == (14 if form == "ipad" else 0))
            hosted.report(f"{CASE} passed 1/1 on {form}, light and dark, {len(images)} images, simulator shut down")
        require(integration() == initial)
        verify_output(staging, receipts)
        require(not output.exists() and not output.is_symlink())
        staging.rename(output)
    verify_output(output, receipts)
    hosted.report(f"{output.name} contains {len(receipts)} synthetic views, including blank creation sheets.")
    hosted.report("Excluded generator and tab shell, real accounts, populated credentials, keyboard and system settings.")
    with Path(os.environ["GITHUB_OUTPUT"]).open("a") as stream:
        print("files<<END_LAYOUT_IMAGES", file=stream)
        for filename in sorted(receipts):
            print(output / filename, file=stream)
        print("END_LAYOUT_IMAGES", file=stream)


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["preflight"]:
            integration()
        elif sys.argv[1:] == ["run"]:
            run()
        else:
            raise ValueError("Unknown action")
    except EVIDENCE_ERRORS as error:
        frame = error.__traceback__
        while frame:
            if frame.tb_frame.f_code.co_filename == __file__:
                print(f"Layout diagnostic at ios_layout_review.py:{frame.tb_lineno}")
            frame = frame.tb_next
        sys.exit("Layout fixture, isolation or evidence check failed")
