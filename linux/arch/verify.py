import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify_disposable import Resource, SIGNALS, docker, interrupted, require, state

DESKTOP = "linux/arch/io.damao.realcoffee.desktop"
SOURCES = ("Cargo.toml", "crates/rc-core/Cargo.toml", "crates/rc-core/src",
           "crates/rc-core/tests/*.rs", "linux/Cargo.toml", "linux/Cargo.lock", "linux/src", DESKTOP)
UNKNOWN = ("unknown", "unknown")
REGISTRY_ERRORS = (
    ("authorization", ("failed to authorize:", "failed to fetch anonymous token:")),
    ("request", ("failed to do request:", "unexpected status from ")),
)
PACKAGE_ERRORS = (
    ("download", ("error: failed retrieving file ",
                  "error: failed to commit transaction (failed to retrieve some files)")),
    ("unavailable", ("error: target not found:",)),
    ("integrity", ("sha256sum: WARNING: ", "error: failed to commit transaction (invalid or corrupted package")),
)
DEPENDENCY_ERRORS = (
    ("download", ("error: failed to download ", "error: download of ")),
    ("resolution", ("error: failed to select a version for ", "error: no matching package named ")),
    ("lockfile", ("error: cannot update the lock file ",)),
)
IMAGE_STEPS = (
    (r"\[internal\] load metadata for ", "registry", REGISTRY_ERRORS),
    (r"\[desktop \d+/\d+\] FROM ", "registry", REGISTRY_ERRORS),
    (r"\[desktop \d+/\d+\] RUN printf ", "desktop-packages", PACKAGE_ERRORS),
    (r"\[builder \d+/\d+\] RUN pacman -S ", "toolchain", PACKAGE_ERRORS),
    (r"\[builder \d+/\d+\] RUN mkdir fetch && tar ", "dependency-fetch", DEPENDENCY_ERRORS),
)


def git(*args):
    return subprocess.check_output(["git", *args], timeout=30)


def prepare(root):
    sha = os.environ["GITHUB_SHA"]
    require(re.fullmatch("[0-9a-f]{40}", sha) and git("rev-parse", "HEAD").strip() == sha.encode())
    require(not git("status", "--porcelain"))
    epoch = git("show", "-s", "--format=%ct", sha).decode().strip()
    source = git("archive", "--format=tar", sha, *SOURCES)
    checksum = hashlib.sha256(source).hexdigest()
    desktop = hashlib.sha256(git("show", f"{sha}:{DESKTOP}")).hexdigest()
    print(f"Arch source {sha} epoch {epoch} sha256 {checksum}")
    (root / "source.tar").write_bytes(source)
    for name in ("Dockerfile", "PKGBUILD", "lifecycle.py", "smoke.py"):
        (root / name).write_bytes(git("show", f"{sha}:linux/arch/{name}"))
    recipe = hashlib.sha256((root / "PKGBUILD").read_bytes()).hexdigest()
    return [f"RC_REVISION={sha}", f"SOURCE_DATE_EPOCH={epoch}",
            f"RC_SOURCE_SHA256={checksum}", f"RC_DESKTOP_SHA256={desktop}", f"RC_PKGBUILD_SHA256={recipe}"]


def unique_build_event(pattern, progress):
    matches = re.finditer(pattern, progress, re.M)
    event = next(matches, None)
    if next(matches, None) is not None:
        return None
    return event


def image_failure(failure):
    progress = None
    for stream in (failure.stdout, failure.stderr):
        if not stream:
            continue
        if len(stream) > 2 * 1024 * 1024:
            return UNKNOWN
        if isinstance(stream, bytes):
            stream = stream.decode(errors="replace")
        if re.search(r"^#[0-9]+ ", stream, re.M):
            if progress is not None:
                return UNKNOWN
            progress = stream
    if not progress:
        return UNKNOWN
    error = unique_build_event(r"^(#[0-9]+) ERROR: *", progress)
    if not error or len(error[1]) > 9:
        return UNKNOWN
    step = error[1]
    header = unique_build_event(rf"^{step} (?=\[)", progress)
    if not header or header.start() > error.start():
        return UNKNOWN
    if re.search(rf"^{step} (?:DONE|CACHED|CANCELED)\b", progress, re.M):
        return UNKNOWN
    for pattern, phase, signatures in IMAGE_STEPS:
        if not re.compile(pattern).match(progress, header.end()):
            continue
        if phase == "registry":
            positions = (error.end(),)
        else:
            timestamp = re.compile(rf"^{step} [0-9]+\.[0-9]+ ", re.M)
            positions = (event.end() for event in timestamp.finditer(progress, header.end(), error.start()))
        reasons = set()
        for position in positions:
            for reason, prefixes in signatures:
                if progress.startswith(prefixes, position):
                    reasons.add(reason)
        if len(reasons) != 1:
            return phase, "unknown"
        return phase, reasons.pop()
    return UNKNOWN


def image(context, resource, target):
    identifier = context.parent / target
    print(f"Preparing pinned Arch {target} userspace")
    try:
        docker("build", "--pull", "--target", target, "--label", resource.label,
               "--iidfile", str(identifier), str(context), timeout=900)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as failure:
        failure.cmd = "<redacted>"
        if isinstance(failure, subprocess.TimeoutExpired):
            failure.args = (failure.cmd, failure.timeout)
            status = "timeout"
        else:
            failure.args = (failure.returncode, failure.cmd)
            status = f"exit={failure.returncode}"
        phase, reason = image_failure(failure)
        print(f"Arch image build failed ({status} phase={phase} reason={reason})", file=sys.stderr)
        raise
    return resource.claim(identifier.read_text().strip())


def create(resource, image, inputs, builder=None):
    if builder is None:
        user = "10001:10001"
        workdir = "/home/builder/package"
        flags = ["--volume", "/output"]
        environment = ["HOME=/home/builder", "USER=builder", "CARGO_NET_OFFLINE=true",
                       "CARGO_BUILD_JOBS=2", "PKGDEST=/output"]
    else:
        user = "0:0"
        workdir = "/"
        flags = ["--volumes-from", f"{builder}:ro"]
        for capability in ("CHOWN", "DAC_OVERRIDE", "FOWNER", "KILL", "SETUID", "SETGID", "SYS_CHROOT"):
            flags.append(f"--cap-add={capability}")
        environment = ["HOME=/root"]
    identifier = resource.claim(docker(
        "create", "--pull=never", "--label", resource.label, "--network=none",
        "--init", "--log-driver=none", "--no-healthcheck", "--cap-drop=ALL",
        "--security-opt=no-new-privileges", "--pids-limit=512", "--ulimit", "core=0:0",
        "--user", user, "--workdir", workdir, *flags, "--entrypoint", "/usr/bin/env",
        image, "-i", "PATH=/usr/bin", "LANG=C.UTF-8", *environment, *inputs,
        "python3", "-IBu", "/opt/check/lifecycle.py",
    ))
    config, = json.loads(docker("inspect", "--type=container", identifier))
    host = config["HostConfig"]
    require(host["NetworkMode"] == "none" and not host["Privileged"] and config["Config"]["User"] == user)
    mount, = config["Mounts"]
    require(mount["Type"] == "volume" and mount["Destination"] == "/output")
    require(mount["RW"] == (builder is None) and re.fullmatch("[0-9a-f]{64}", mount["Name"]))
    return identifier, mount["Name"]


def check(identifier, timeout, expected):
    result = subprocess.run(["docker", "start", "--attach", identifier],
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    output = result.stdout.decode().splitlines()
    for line in output:
        print(line)
    if result.returncode:
        for location in re.findall(rb'File "/opt/check/lifecycle.py", line (\d+)', result.stderr):
            print(f"Arch verification stopped at lifecycle.py:{int(location)}")
    require(result.returncode == 0 and state(identifier) == "exited 0" and output[-1] == expected)


def main():
    require(os.environ["GITHUB_ACTIONS"] == "true" and os.environ["RUNNER_ENVIRONMENT"] == "github-hosted")
    require(os.environ["GITHUB_REPOSITORY"] == "nervouna/real-coffee" and os.environ["GITHUB_JOB"] == "arch")
    require(os.environ["RUNNER_OS"] == "Linux" and os.environ["RUNNER_ARCH"] == "X64")
    for sig in SIGNALS:
        signal.signal(sig, interrupted)
    with (
        tempfile.TemporaryDirectory(dir=os.environ["RUNNER_TEMP"]) as path,
        Resource("image") as runtime,
        Resource("image") as tools,
    ):
        root = Path(path)
        context = root / "context"
        context.mkdir()
        inputs = prepare(context)
        desktop = image(context, runtime, "desktop")
        toolchain = image(context, tools, "builder")
        with Resource("container") as build:
            builder, volume = create(build, toolchain, inputs)
            print("Building release packages without network or host mounts")
            check(builder, 1260, "Unsigned build and packaging revision ready")
            with Resource("container") as test:
                container, mounted = create(test, desktop, inputs, builder)
                require(mounted == volume)
                print("Checking the read-only packages in a fresh offline Arch root")
                check(container, 300, "Removal, unrelated data preservation and empty credential storage passed")
        require(not docker("volume", "ls", "--quiet", "--filter", f"name={volume}"))
    require(not root.exists() and not git("status", "--porcelain"))
    print("Removed Arch roots, private package volume, images and build context")


if __name__ == "__main__":
    main()
