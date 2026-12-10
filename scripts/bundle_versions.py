#!/usr/bin/env python3
import pathlib
import plistlib
import sys

BUNDLES = (
    "",
    "Contents/PlugIns/RealCoffeeAutoFill.appex",
    "Contents/Helpers/RealCoffeeNativeMessagingHost.app",
)


def bundle_version(bundle: pathlib.Path) -> str | None:
    try:
        with (bundle / "Contents" / "Info.plist").open("rb") as handle:
            value = plistlib.load(handle).get("CFBundleVersion")
    except (OSError, plistlib.InvalidFileException):
        return None
    return value if isinstance(value, str) else None


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print("usage: bundle_versions.py <app> <n>", file=sys.stderr)
        return 2
    app = pathlib.Path(argv[1])
    expected = argv[2]
    status = 0
    for relative in BUNDLES:
        bundle = app / relative
        actual = bundle_version(bundle)
        if actual != expected:
            print(
                f"FAIL CFBundleVersion of {bundle} is {actual!r}, expected {expected!r}",
                file=sys.stderr,
            )
            status = 1
    return status


if __name__ == "__main__":
    sys.exit(main(sys.argv))
