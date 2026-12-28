import hashlib
import os
import re
import stat
import subprocess
import tarfile
import tempfile
from pathlib import Path

NAME = "real-coffee-prototype"
BINARY = "usr/bin/real-coffee-prototype"
DESKTOP = "usr/share/applications/io.damao.realcoffee.desktop"
FILES = {BINARY: 0o755, DESKTOP: 0o644}
DIRS = {"usr", "usr/bin", "usr/share", "usr/share/applications"}
METADATA = {".BUILDINFO", ".MTREE", ".PKGINFO"}
DEPENDS = {"adwaita-icon-theme", "glib2", "glibc", "gtk4>=1:4.12", "libgcc", "pango"}
INPUT = Path("/home/builder/package")
OUTPUT = Path("/output")
HOME = Path("/home/preview")
SENTINEL = HOME / "unrelated"
NEIGHBOR = Path("/usr/share/applications/unrelated.keep")
REVISION = os.environ["RC_REVISION"]
EPOCH = os.environ["SOURCE_DATE_EPOCH"]


def require(condition):
    if not condition:
        raise RuntimeError


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def report_smoke_failure(errors):
    causes = {
        b"PermissionError": "permission denied",
        b"FileNotFoundError": "required file unavailable",
        b"ChildProcessError": "compositor exited early",
        b"TimeoutError": "condition timed out",
        b"subprocess.TimeoutExpired": "command timed out",
        b"subprocess.CalledProcessError": "command failed",
    }
    for line in errors.splitlines():
        reason = causes.get(line.partition(b":")[0])
        if reason:
            print(f"Wayland verification failed ({reason})")
            break
    for location in re.findall(rb'File "/opt/check/smoke.py", line (\d+)', errors):
        print(f"Wayland verification stopped at smoke.py:{int(location)}")


def run(*command, status=0, timeout=30, **kwargs):
    result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, **kwargs)
    if result.returncode != status:
        if command[0] == "dbus-run-session":
            report_smoke_failure(result.stderr)
        raise RuntimeError
    return result.stdout.decode().strip()


def build():
    require(os.getuid() == 10001 and Path.cwd() == INPUT)
    require(re.search(r"^CapEff:\s*0+$", Path("/proc/self/status").read_text(), re.M))
    require(digest(INPUT / "source.tar") == os.environ["RC_SOURCE_SHA256"])
    require(not list(OUTPUT.iterdir()))
    for program in ("makepkg", "cargo", "rustc"):
        print(run(program, "--version").splitlines()[0])
    print("Building offline as uid 10001")
    run("makepkg", "--nosign", "--noconfirm", timeout=1200)
    run("makepkg", "--nosign", "--noconfirm", "--repackage", env={**os.environ, "RC_PKGREL": "2"}, timeout=60)
    require(len(list(OUTPUT.iterdir())) == 2)
    print("Unsigned build and packaging revision ready")


def inspect_package(release):
    version = f"0.1.0.r{EPOCH}.g{REVISION[:12]}-{release}"
    path = OUTPUT / f"{NAME}-{version}-x86_64.pkg.tar.zst"
    require(path.is_file() and not path.is_symlink())
    with tarfile.open(path, "r:zst") as package:
        require(sorted(package.getnames()) == sorted(DIRS | METADATA | set(FILES)))
        for item in package:
            require(item.uid == item.gid == 0)
            if item.name in DIRS:
                require(item.isdir() and item.mode == 0o755)
            else:
                require(item.isfile() and item.mode == FILES.get(item.name, 0o644))
        info = package.extractfile(".PKGINFO").read().decode().splitlines()
        for field, value in (
            ("pkgname", NAME), ("pkgver", version), ("arch", "x86_64"), ("builddate", EPOCH),
            ("url", f"https://github.com/nervouna/real-coffee/tree/{REVISION}"),
        ):
            require(info.count(f"{field} = {value}") == 1)
        require({line[9:] for line in info if line.startswith("depend = ")} == DEPENDS)
        buildinfo = package.extractfile(".BUILDINFO").read().decode().splitlines()
        require(f"pkgbuild_sha256sum = {os.environ['RC_PKGBUILD_SHA256']}" in buildinfo)
        checksums = {name: hashlib.sha256(package.extractfile(name).read()).hexdigest() for name in FILES}
        require(checksums[DESKTOP] == os.environ["RC_DESKTOP_SHA256"])
    print(f"Verified {path.name} sha256 {digest(path)}")
    return path, version, checksums


def preserved():
    for path in (SENTINEL, NEIGHBOR):
        require(not path.is_symlink() and path.read_bytes() == b"unrelated")
    for path in HOME.rglob("*"):
        if path != SENTINEL:
            require(path.is_dir() and not path.is_symlink())


def prepare_compositor():
    source = Path("/usr/bin/sway")
    target = Path("/opt/check/sway")
    require(run("pacman", "-Qoq", source) == "sway")
    require(run("pacman", "-Q", "sway") == "sway 1:1.12-4")
    require(source.is_file() and not source.is_symlink())
    with target.open("xb") as executable:
        executable.write(source.read_bytes())
    target.chmod(0o555)
    metadata = target.lstat()
    require(metadata.st_uid == metadata.st_gid == 0 and stat.S_IMODE(metadata.st_mode) == 0o555)
    require(digest(target) == digest(source))
    require("security.capability" not in os.listxattr(target))
    print("Verified the pinned Sway executable without file capabilities")


def launch():
    with tempfile.TemporaryDirectory() as runtime:
        os.chown(runtime, 10002, 10002)
        environment = {
            "HOME": str(HOME), "PATH": "/usr/bin", "LANG": "C.UTF-8",
            "XDG_RUNTIME_DIR": runtime, "XDG_CACHE_HOME": f"{runtime}/cache",
            "XDG_CONFIG_HOME": str(HOME / ".config"), "XDG_STATE_HOME": str(HOME / ".local/state"),
            "XDG_DATA_HOME": str(HOME / ".local/share"), "GSETTINGS_BACKEND": "memory",
            "GDK_BACKEND": "wayland", "GSK_RENDERER": "cairo", "GTK_A11Y": "atspi",
            "WLR_BACKENDS": "headless", "WLR_HEADLESS_OUTPUTS": "1", "WLR_RENDERER": "pixman",
            "WLR_LIBINPUT_NO_DEVICES": "1",
        }
        outcome = run(
            "dbus-run-session", "--", "python3", "-IB", "/opt/check/smoke.py",
            env=environment, cwd=HOME, user=10002, group=10002, extra_groups=[], timeout=65,
        )
        require(outcome.splitlines().count("Signed-out window verified") == 1)
    preserved()


def installed(version, checksums):
    require(run("pacman", "-Q", NAME) == f"{NAME} {version}")
    run("pacman", "-Qkk", NAME)
    paths = {Path(value) for value in run("pacman", "-Qql", NAME).splitlines()}
    require(paths == {Path("/") / name for name in DIRS | set(FILES)})
    for name, mode in FILES.items():
        path = Path("/") / name
        metadata = path.lstat()
        require(metadata.st_uid == metadata.st_gid == 0)
        require(stat.S_ISREG(metadata.st_mode) and stat.S_IMODE(metadata.st_mode) == mode)
        require(digest(path) == checksums[name])
    desktop = Path("/") / DESKTOP
    run("desktop-file-validate", desktop)
    lines = desktop.read_text().splitlines()
    require("Name=Real Coffee Prototype" in lines and "Terminal=false" in lines)
    require([line for line in lines if line.startswith("Exec=")] == [f"Exec=/{BINARY}"])
    preserved()
    launch()


def absent():
    run("pacman", "-Q", NAME, status=1)
    for name in FILES:
        require(not os.path.lexists(Path("/") / name))
    preserved()


def lifecycle():
    require(os.getuid() == 0 and os.statvfs(OUTPUT).f_flag & os.ST_RDONLY)
    require(not INPUT.exists())
    run("pacman", "-Q", "rust", status=1)
    print(run("pacman", "-Q", "pacman", "gtk4", "sway", "python", "at-spi2-core"))
    prepare_compositor()
    previous, old_version, old_files = inspect_package(1)
    candidate, version, files = inspect_package(2)
    print("Manifest root:root 0755 executable and directories, 0644 launcher and package metadata")
    for name in sorted(DIRS | METADATA | set(FILES)):
        print(name)
    initial = run("pacman", "-Q")
    for path in (SENTINEL, NEIGHBOR):
        with path.open("xb") as handle:
            handle.write(b"unrelated")
    absent()
    run("pacman", "-U", "--noconfirm", previous)
    installed(old_version, old_files)
    print("Fresh install and signed-out Wayland launch passed")
    with tempfile.TemporaryDirectory() as hooks:
        marker = Path(hooks) / "invoked"
        (Path(hooks) / "reject.hook").write_text(
            f"[Trigger]\nType = Package\nOperation = Upgrade\nTarget = {NAME}\n"
            "[Action]\nWhen = PreTransaction\nDescription = Reject prototype upgrade\n"
            f'Exec = /usr/bin/sh -c "touch {marker} && false"\nAbortOnFail\n'
        )
        run("pacman", "-U", "--noconfirm", "--hookdir", hooks, candidate, status=1)
        require(marker.is_file())
    installed(old_version, old_files)
    print("Rejected upgrade preserved the working signed-out installation")
    run("pacman", "-U", "--noconfirm", candidate)
    installed(version, files)
    print("Upgrade and signed-out Wayland restart passed")
    run("pacman", "-R", "--noconfirm", NAME)
    absent()
    require(run("pacman", "-Q") == initial)
    print("Removal, unrelated data preservation and empty credential storage passed")


if __name__ == "__main__":
    require(Path("/.dockerenv").is_file() and Path(__file__) == Path("/opt/check/lifecycle.py"))
    require(os.listdir("/sys/class/net") == ["lo"])
    if os.getuid() == 10001:
        build()
    else:
        lifecycle()
