import contextlib
import json
import sys
import tempfile
from pathlib import Path

import generator_widths as ios
import hosted
import website_icons as icons
from website_icons import IOS, require


TABLET = "iPad Pro 13-inch (M5)"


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


def export(result, output, identifier, model):
    print("Icon phase xcresult-destination")
    nodes = ios.verified_tests(result, identifier, model)
    form = "iphone" if model == ios.PRIMARY_MODEL else "ipad"
    icons.export(IOS, result, output, nodes, form)


def exercise(binary, device, output, icon):
    identifier = device["udid"]
    model = device["name"]
    hosted.report(f"Checking {model} on iOS {ios.IOS_VERSION}")
    with tempfile.TemporaryDirectory(dir=binary.parent) as temp:
        root = Path(temp)
        result = root / "icons.xcresult"
        with contextlib.ExitStack() as services:
            try:
                ios.simctl("bootstatus", identifier, "-b", timeout=ios.BOOT_TIMEOUT)
                command = ios.app_command("test", identifier, ios.DERIVED_DATA)
                if model == ios.PRIMARY_MODEL:
                    icons.build_fixture(IOS, root, command)
                server = services.enter_context(icons.seeded_server(binary, root, icon))
                icons.run_case(IOS, server, result, icon, command)
            finally:
                ios.simctl("shutdown", identifier, timeout=60)
        export(result, output, identifier, model)
    hosted.report(f"{IOS.case} passed 1/1 on {model}, hit, fallback and switch verified")


def main():
    binary, output, icon = icons.prepare(IOS)
    for device in devices():
        exercise(binary, device, output, icon)
    icons.verify_output(IOS, output)


if __name__ == "__main__":
    try:
        main()
    except icons.EVIDENCE_ERRORS:
        sys.exit("Website icon fixture, isolation or evidence check failed")
