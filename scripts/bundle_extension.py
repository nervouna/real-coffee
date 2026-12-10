#!/usr/bin/env python3
import json
import pathlib
import shutil
import sys
import zipfile


def fail(message: str) -> int:
    print(f"error: {message}", file=sys.stderr)
    return 1


def copy(dist: pathlib.Path, dest: pathlib.Path) -> int:
    shutil.rmtree(dest, ignore_errors=True)
    manifest_path = dist / "manifest.json"
    if not manifest_path.is_file():
        return fail(f"{manifest_path} is missing; build the extension with scripts/package-extension.sh")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return fail(f"{manifest_path} is unreadable: {error}")
    key = manifest.get("key") if isinstance(manifest, dict) else None
    if not isinstance(key, str) or not key:
        return fail(f"{manifest_path} has no key; the extension ID would depend on the folder it is loaded from")
    shutil.copytree(dist, dest)
    return 0


def verify(bundled: pathlib.Path, archive: pathlib.Path) -> int:
    if not bundled.is_dir():
        return fail(f"{bundled} is missing from the app")
    on_disk = {
        path.relative_to(bundled).as_posix(): path.read_bytes()
        for path in bundled.rglob("*")
        if path.is_file()
    }
    with zipfile.ZipFile(archive) as zf:
        in_zip = {info.filename: zf.read(info) for info in zf.infolist() if not info.is_dir()}
    problems = [f"missing from the app: {name}" for name in sorted(in_zip.keys() - on_disk.keys())]
    problems += [f"not in {archive}: {name}" for name in sorted(on_disk.keys() - in_zip.keys())]
    problems += [
        f"differs from {archive}: {name}"
        for name in sorted(in_zip.keys() & on_disk.keys())
        if in_zip[name] != on_disk[name]
    ]
    if problems:
        return fail(f"{bundled} does not match {archive}:\n" + "\n".join(problems))
    return 0


def main(argv: list[str]) -> int:
    if len(argv) != 4 or argv[1] not in ("copy", "verify"):
        print("usage: bundle_extension.py copy <dist> <dest> | verify <bundled> <zip>", file=sys.stderr)
        return 2
    first, second = pathlib.Path(argv[2]), pathlib.Path(argv[3])
    return copy(first, second) if argv[1] == "copy" else verify(first, second)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
