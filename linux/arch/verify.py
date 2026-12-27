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


def image(context, resource, target):
    identifier = context.parent / target
    print(f"Preparing pinned Arch {target} userspace")
    docker("build", "--pull", "--target", target, "--label", resource.label,
           "--iidfile", str(identifier), str(context), timeout=900)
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
