import json
import platform
import subprocess
import sys
import tempfile
from pathlib import Path

import generator_widths as ios
import hosted
import website_icons as icons
from website_icons import MAC, require


def test_nodes(results):
    device, = results["devices"]
    require(device["platform"] == "macOS" and device["architecture"] == "arm64")
    require(device["osVersion"] == platform.mac_ver()[0])
    require(isinstance(results["testNodes"], list))
    return results["testNodes"]


def main():
    binary, output, icon = icons.prepare(MAC)
    hosted.report(f"Checking synthetic website icons in apple-live on macOS {platform.mac_ver()[0]}")
    with tempfile.TemporaryDirectory(dir=binary.parent) as temp:
        root = Path(temp)
        result = root / "icons.xcresult"
        command = [
            "xcodebuild", "test", "-project", "apple/RealCoffee.xcodeproj", "-scheme", "RealCoffee",
            "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", root / "DerivedData",
            "-jobs", "2", "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
            "-default-test-execution-time-allowance", "60", "-maximum-test-execution-time-allowance", "180",
        ]
        icons.build_fixture(MAC, root, command)
        with icons.seeded_server(binary, root, icon) as server:
            icons.run_case(MAC, server, result, icon, command)
        print("Icon phase xcresult-destination")
        require(not result.is_symlink() and result.is_dir())
        data = subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
            stderr=subprocess.PIPE, timeout=60,
        )
        nodes = test_nodes(json.loads(data, object_pairs_hook=ios.unique_fields))
        icons.export(MAC, result, output, nodes, "mac")
    icons.verify_output(MAC, output)
    hosted.report(f"{MAC.target}/{MAC.case} passed 1/1 on macOS, hit, fallback and switch verified")


if __name__ == "__main__":
    try:
        main()
    except icons.EVIDENCE_ERRORS:
        sys.exit("Mac website icon fixture, isolation or evidence check failed")
