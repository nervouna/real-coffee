#!/usr/bin/env python3
import pathlib
import plistlib
import sys

SANDBOX = "com.apple.security.app-sandbox"
NETWORK_CLIENT = "com.apple.security.network.client"


def problem(path: pathlib.Path) -> str | None:
    try:
        with path.open("rb") as handle:
            entitlements = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError):
        return "cannot be read as a plist"
    if not isinstance(entitlements, dict):
        return "is not a dictionary"
    if entitlements.get(SANDBOX) is True and entitlements.get(NETWORK_CLIENT) is not True:
        return f"sets {SANDBOX} without {NETWORK_CLIENT}"
    return None


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print("usage: entitlements_network.py [root]", file=sys.stderr)
        return 2
    root = pathlib.Path(argv[1]) if len(argv) == 2 else pathlib.Path(__file__).resolve().parent.parent
    status = 0
    for path in sorted((root / "apple").rglob("*.entitlements")):
        reason = problem(path)
        if reason:
            print(f"FAIL {path.relative_to(root).as_posix()} {reason}", file=sys.stderr)
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
