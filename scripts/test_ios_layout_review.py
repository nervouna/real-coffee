import hashlib
import io
import json
import os
import struct
import subprocess
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest.mock import patch

import ios_layout_review as review


class LayoutEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.form = "iphone"
        self.names = review.inventory(self.form)
        self.context = "current-integration"

    def test_only_the_dedicated_hosted_pull_request_can_define_a_run(self):
        repo = "nervouna/real-coffee"
        branch = "733-ios-layout-review"
        head = {"ref": branch, "repo": {"full_name": repo}, "sha": "a" * 40}
        base = {"ref": "main", "repo": {"full_name": repo}, "sha": "b" * 40}
        event = {"number": 81, "pull_request": {"head": head, "base": base, "number": 81}}
        merge = "c" * 40
        tree = "d" * 40
        env = {
            "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS", "RUNNER_ARCH": "ARM64",
            "GITHUB_ACTIONS": "true", "GITHUB_JOB": "ios-layout-review", "GITHUB_REPOSITORY": repo,
            "GITHUB_EVENT_NAME": "pull_request", "GITHUB_HEAD_REF": branch, "GITHUB_BASE_REF": "main",
            "GITHUB_REF": "refs/pull/81/merge", "GITHUB_RUN_ID": "123", "GITHUB_RUN_ATTEMPT": "2",
            "GITHUB_SHA": merge, "GITHUB_WORKFLOW_SHA": merge,
            "GITHUB_WORKFLOW_REF": f"{repo}/.github/workflows/ios-layout-review.yml@refs/pull/81/merge",
            "RC_LAYOUT_REQUEST": f"{head['sha']}/{base['sha']}/{merge}/123/2",
        }
        expected = review.binding(env, event, tree)
        self.assertIn(env["RC_LAYOUT_REQUEST"], expected)
        self.assertIn(tree, expected)
        for source, key, value in (
            (env, "GITHUB_EVENT_NAME", "push"), (env, "GITHUB_HEAD_REF", "other"),
            (env, "GITHUB_BASE_REF", "other"), (env, "GITHUB_JOB", "apple"),
            (env, "GITHUB_REPOSITORY", "other/repo"), (env, "RUNNER_ENVIRONMENT", "self-hosted"),
            (env, "GITHUB_WORKFLOW_REF", "other"), (env, "GITHUB_WORKFLOW_SHA", "f" * 40),
            (env, "GITHUB_RUN_ATTEMPT", "1"), (env, "GITHUB_RUN_ID", "124"),
            (env, "GITHUB_REF", "refs/pull/82/merge"), (event, "number", 82),
            (env, "RC_LAYOUT_REQUEST", "enabled"), (head, "ref", "main"), (base, "ref", "other"),
            (head["repo"], "full_name", "fork/repo"), (base["repo"], "full_name", "fork/repo"),
            (head, "sha", "e" * 40), (base, "sha", "e" * 40),
        ):
            with self.subTest(key=key), patch.dict(source, {key: value}), self.assertRaises(ValueError):
                review.binding(env, event, tree)

    def test_simulator_identity_ignores_boot_metadata_and_rejects_substitution(self):
        phone = {
            "udid": "11111111-1111-1111-1111-111111111111", "name": "iPhone 17",
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17",
            "state": "Shutdown", "isAvailable": True, "dataPathSize": 7,
        }
        tablet = dict(phone, udid="22222222-2222-2222-2222-222222222222", name=review.simulators.TABLET,
                      deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5")
        with patch.object(review.simulators, "devices", return_value=(phone, tablet)):
            before = review.destinations()
            tablet.update(lastBootedAt="recently", dataPathSize=144)
            self.assertEqual(before, review.destinations())
            for key, value in (
                ("udid", "33333333-3333-3333-3333-333333333333"), ("deviceTypeIdentifier", "changed"),
            ):
                with patch.dict(tablet, {key: value}):
                    self.assertNotEqual(before, review.destinations())
            with patch.object(review.ios, "RUNTIME", "other"):
                self.assertNotEqual(before, review.destinations())
            for key, value in (("name", "iPad mini"), ("state", "Booted"), ("isAvailable", False)):
                with patch.dict(tablet, {key: value}), self.assertRaises(ValueError):
                    review.destinations()

    def test_only_a_matching_debug_host_and_session_can_request_layouts(self):
        phone = "11111111-1111-1111-1111-111111111111"
        nonce = "22222222-2222-4222-8222-222222222222"
        tree = "d" * 40
        initial = "/".join([
            "ios-layout-review", "733-ios-layout-review", "main", "a" * 40, "b" * 40, "c" * 40, "23", "2", tree,
        ])
        context = f"{initial}/iphone/{phone}/{nonce}"
        result = self.root / "review.xcresult"
        derived = self.root / "DerivedData"
        with patch.dict(os.environ, {"TEST_RUNNER_OTHER": "extra"}):
            with patch.object(review.ios, "selected_developer", return_value=self.root):
                command, env = review.layout_invocation(phone, result, context, derived)
                self.assertEqual(command[command.index("-project") + 1], "apple/LayoutReview.xcodeproj")
                self.assertEqual(command[command.index("-scheme") + 1], "LayoutReview")
                self.assertEqual(command[command.index("-configuration") + 1], "Debug")
                self.assertEqual(command[command.index("-destination") + 1], "id=" + phone)
                self.assertIn("-only-testing:LayoutReviewTests/iOSLayoutReviewTests/testSyntheticLayouts", command)
                stamp = hashlib.sha256(context.encode()).hexdigest()
                self.assertIn("RC_LAYOUT_CONTEXT_SHA256=" + stamp, command)
                self.assertEqual(env["TEST_RUNNER_RC_LAYOUT_CONTEXT"], context)
                self.assertNotIn("TEST_RUNNER_OTHER", env)
                self.assertNotIn("XCTestConfigurationFilePath", env)
                self.assertNotIn("RealCoffeeiOS", command)
                next_context = context.replace("/2/", "/3/")
                rerun, rerun_env = review.layout_invocation(phone, result, next_context, derived)
                self.assertNotIn("RC_LAYOUT_CONTEXT_SHA256=" + stamp, rerun)
                self.assertEqual(rerun_env["TEST_RUNNER_RC_LAYOUT_CONTEXT"], next_context)
                with patch.object(review.ios, "app_command", return_value=command):
                    with self.assertRaises(ValueError):
                        review.layout_invocation(phone, result, context, derived)
                for old, new in (
                    (phone, nonce), (nonce, phone), (nonce, ""), (nonce, nonce + "/extra"),
                    ("iphone", "unknown"), ("733-ios-layout-review", "main"), ("main", "other"),
                    ("/23/", "/0/"), ("/2/", "/02/"), (tree, tree.upper()),
                ):
                    with self.subTest(old=old), self.assertRaises(ValueError):
                        review.layout_invocation(phone, result, context.replace(old, new), derived)

    def test_layout_diagnostics_only_report_fixed_stages_and_source_locations(self):
        output = io.StringIO()
        with patch("sys.stdout", output):
            review.diagnose(b"/private/path/iOSLayoutReviewTests.swift:74: error: Layout stage: context\n"
                            b"Other.swift:18: private details\nLayout stage: unknown\n** TEST FAILED **\n"
                            b"Layout stage: viewport\nLayout position: light detail api\n"
                            b"Layout position: light detail api extra\nLayout position: light detail unlisted\n"
                            b"LayoutReviewHost.swift:12: error: private details\n")
        self.assertEqual(set(output.getvalue().splitlines()), {
            "Layout stage: context", "Layout stage: test-failed",
            "Layout stage: viewport", "Layout position: light detail api",
            "Layout diagnostic at iOSLayoutReviewTests.swift:74",
            "Layout diagnostic at LayoutReviewHost.swift:12",
        })

    def test_split_diagnostics_keep_distinct_rejections_and_drop_observed_values(self):
        categories = (
            "split", "collapsed", "column", "scroll", "rawHeight", "missingBody", "bodyWidth",
            "bodyHeight", "visibleHeight", "visibleWidth", "headingMissing", "headingMismatch",
            "headingClipped", "extentMismatch", "ambiguous", "frameWidth", "frameHeight",
            "transformedHeight", "viewportHeight", "viewportWidth", "clippedHeight", "clippedWidth",
            "titleRegion", "recognition", "emptyReading", "ambiguousReading", "incorrectReading",
            "hierarchy", "responders", "accessibility", "crop", "compute",
        )
        lines = ["Layout stage: " + category for category in categories]
        extras = ["Layout stage: rawHeight extra", "Layout stage: heading: arbitrary", "Layout stage: 384"]
        output = io.StringIO()
        with patch("sys.stdout", output):
            review.diagnose("\n".join([*lines, *extras, *reversed(lines)]).encode())
        self.assertEqual(output.getvalue().splitlines(), sorted(lines))

    def test_detail_evidence_reports_only_fixed_observation_categories(self):
        observations = (
            "backing", "bodySafe", "bodyMargins", "columnMargins", "underlay", "aligned", "unaligned",
            "header", "navigation", "noTitle", "pendingReading", "readTitle",
        )
        lines = ["Layout evidence: " + category for category in observations]
        extras = ["Layout evidence: underlay 384", "Layout evidence: unknown", "Layout evidence: header content"]
        output = io.StringIO()
        with patch("sys.stdout", output):
            review.diagnose("\n".join([*lines, *extras, *reversed(lines)]).encode())
        self.assertEqual(output.getvalue().splitlines(), sorted(lines))

    def test_only_the_last_allowlisted_checkpoint_survives_a_missing_assertion(self):
        for step in (
            "run destination", "run fixture", "light startup none present", "dark two-step none validate",
            "dark vault none sample", "light detail login navigation", "light detail login body",
            "light detail login accessibility", "dark detail note render", "dark detail card crop",
            "dark detail ssh compute", "light detail api recognize", "dark detail identity reading",
            "dark close-large-type note recorded", "light settings unavailable teardown", "run attachments", "run receipt",
        ):
            output = io.StringIO()
            with self.subTest(step=step), patch("sys.stdout", output):
                review.diagnose(
                    b"Layout checkpoint: light privacy none present\n"
                    b"/private/path: Layout checkpoint: " + step.encode() + b"\r\n"
                    b"Layout checkpoint: light detail unknown sample\nLayout checkpoint: dark editor login private\n"
                    b"Layout checkpoint: dark settings api validate\nLayout checkpoint: light detail api body extra\n"
                    b"Layout checkpoint: run attachments /private/path\nLayout checkpoint: run compute\n"
                )
            self.assertEqual(output.getvalue(), "Layout checkpoint: " + step + "\n")

    def test_process_deadline_and_signals_do_not_imply_a_test_timeout(self):
        for code, kind in ((None, "interrupted"), (124, "deadline"), (-9, "signal"), (143, "signal"), (250, "signal")):
            output = io.StringIO()
            with self.subTest(code=code), patch("sys.stdout", output), patch.object(review, "failure_messages") as reader:
                review.diagnose_exit(code, b"** TEST FAILED **", self.root)
                reader.assert_not_called()
            self.assertEqual(output.getvalue(), "Layout process: " + kind + "\n")

    def test_test_failure_categories_require_observed_evidence(self):
        for message, kind in (
            (b"** TEST FAILED **", "unknown"),
            (b"Restarting after unexpected exit, crash, or test timeout", "interrupted"),
            (b"Test exceeded execution time allowance of 120 seconds", "timeout"),
            (b"Test timed out while waiting for a private value", "timeout"),
            (b"Terminating app due to uncaught exception with private reason", "crash"),
            (b"EXC_BAD_ACCESS at private location", "crash"),
            (b"Application terminated by signal SIGKILL", "terminated"),
            (b"XCTUnwrap failed: private data", "assertion"),
        ):
            output = io.StringIO()
            console = b"build timed out\nTest Suite 'iOSLayoutReviewTests' started\n" + message
            with self.subTest(kind=kind), patch("sys.stdout", output):
                review.diagnose_exit(65, console, self.root / "missing")
            self.assertEqual(output.getvalue(), "Layout process: failed\nLayout failure: " + kind + "\n")

    def test_failed_exercise_reads_only_failure_categories_and_shuts_down(self):
        identifier = "11111111-1111-1111-1111-111111111111"
        result = self.root / "review.xcresult"
        result.mkdir()
        failure = {"nodeType": "Failure Message", "name": "Runner crashed: SIGABRT private details"}
        case = {"nodeType": "Test Case", "name": "timed out", "children": [failure]}
        data = json.dumps({"testNodes": [case]}).encode()
        output = io.StringIO()
        with (
            patch.object(review, "layout_invocation", return_value=(["xcodebuild"], {})),
            patch.object(review.ios, "simctl") as simctl,
            patch.object(review.subprocess, "Popen") as launch,
            patch.object(review.subprocess, "check_output", return_value=data) as reader,
            patch("sys.stdout", output),
        ):
            def finish():
                console = launch.call_args.kwargs["stdout"]
                console.write(b"Layout checkpoint: dark detail card compute\nprivate details\n** TEST FAILED **\n")
                return 65

            launch.return_value.__enter__.return_value.wait.side_effect = finish
            with self.assertRaisesRegex(ValueError, "Layout test failed"):
                review.exercise(identifier, result, self.context, self.root)
            self.assertEqual(simctl.call_args.args, ("shutdown", identifier))
            self.assertEqual(simctl.call_count, 2)
            self.assertEqual(launch.call_count, 1)
            reader.assert_called_once_with(
                ["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result],
                stderr=subprocess.PIPE, timeout=10,
            )
        self.assertEqual(output.getvalue().splitlines(), [
            "Layout stage: test-failed", "Layout checkpoint: dark detail card compute",
            "Layout process: failed", "Layout failure: crash",
        ])

    def test_unavailable_or_malformed_failure_details_remain_unknown(self):
        for data in (b"private", b'{"testNodes": [], "testNodes": []}', b'{"testNodes": [null]}', b'{"testNodes": []}'):
            output = io.StringIO()
            with patch.object(review.subprocess, "check_output", return_value=data), patch("sys.stdout", output):
                review.diagnose_exit(65, b"** TEST FAILED **", self.root)
            self.assertEqual(output.getvalue(), "Layout process: failed\nLayout failure: unknown\n")
        error = subprocess.TimeoutExpired("private", 10)
        with patch.object(review.subprocess, "check_output", side_effect=error):
            self.assertEqual(review.failure_messages(self.root), b"")

    def test_one_pass_from_the_layout_unit_bundle_is_required(self):
        test = {"nodeType": "Test Case", "nodeIdentifier": review.CASE, "result": "Passed"}
        bundle = {"nodeType": "Unit test bundle", "name": review.TARGET, "children": [test]}
        review.verify_case([bundle])
        for source, key, value in (
            (bundle, "nodeType", "UI test bundle"), (bundle, "name", "Other"),
            (bundle, "name", "RealCoffeeiOSTests"),
            (bundle, "children", []), (bundle, "children", [test, test]),
            (test, "nodeIdentifier", "Other/testSyntheticLayouts()"), (test, "result", "Skipped"),
            (test, "children", [{"nodeType": "Failure Message"}]),
            (test, "children", [{"nodeType": "Repetition", "result": "Failed"}]),
            (test, "children", [{"nodeType": "Repetition", "result": "Passed"}] * 2),
        ):
            with self.subTest(key=key), patch.dict(source, {key: value}), self.assertRaises(ValueError):
                review.verify_case([bundle])
        with self.assertRaises(ValueError):
            review.verify_case([bundle, bundle])

    def test_wrong_or_extra_destinations_are_rejected_before_export(self):
        result = self.root / "review.xcresult"
        result.mkdir()
        phone = {"name": review.ios.PRIMARY_MODEL, "udid": "11111111-1111-1111-1111-111111111111"}
        recorded = {
            "modelName": phone["name"], "deviceName": phone["name"], "deviceId": phone["udid"],
            "osVersion": review.ios.IOS_VERSION, "platform": "iOS Simulator",
        }
        test = {"nodeType": "Test Case", "nodeIdentifier": review.CASE, "result": "Passed"}
        bundle = {"nodeType": "Unit test bundle", "name": review.TARGET, "children": [test]}
        for form, devices in (
            ("ipad", [recorded]), ("iphone", [recorded, recorded]), ("iphone", []),
            ("iphone", [dict(recorded, deviceId="22222222-2222-2222-2222-222222222222")]),
            ("iphone", [dict(recorded, modelName=review.simulators.TABLET)]),
            ("iphone", [dict(recorded, osVersion="26.0")]), ("iphone", [dict(recorded, platform="iOS")]),
        ):
            payload = json.dumps({"devices": devices, "testNodes": [bundle]}).encode()
            with patch.object(review.subprocess, "check_output", return_value=payload) as reader:
                with patch.object(review.subprocess, "run") as export, patch.object(review.signal, "alarm"):
                    with self.assertRaises(ValueError):
                        review.collect(result, phone, self.context, form)
                    self.assertLessEqual(reader.call_count, 1)
                    export.assert_not_called()

    def test_inventory_is_per_appearance_and_includes_all_six_variants(self):
        screens = {
            "sign-in", "two-step", "lock", "privacy", "startup", "large-type", "vault", "watchtower",
            "settings-checking", "settings-enabled", "settings-disabled", "settings-unavailable",
        }
        for kind in ("login", "api", "note", "identity", "card", "ssh"):
            screens.update(("detail-" + kind, "editor-" + kind))
        for form in ("ipad", "iphone"):
            if form == "iphone":
                screens.add("settings-top")
            expected = {f"{form}-{style}-{screen}" for style in ("light", "dark") for screen in screens}
            self.assertEqual(review.inventory(form), expected)
        with self.assertRaises(ValueError):
            review.inventory("mac")

    def manifest(self):
        attachments = []
        for index, name in enumerate(sorted(self.names)):
            path = self.root / f"image-{index}.png"
            path.write_bytes(name.encode())
            attachments.append({
                "suggestedHumanReadableName": name + ".png",
                "exportedFileName": path.name,
                "isAssociatedWithFailure": False,
            })
        return {"testIdentifier": review.CASE, "attachments": attachments}

    def read(self, *entries):
        (self.root / "manifest.json").write_text(json.dumps(entries))
        return review.read_images(self.root, self.form)

    def test_exact_manifest_accepts_xcode_names_but_never_unrelated_files(self):
        entry = self.manifest()
        files = entry["attachments"]
        first = files[0]
        name = first["suggestedHumanReadableName"].removesuffix(".png")
        first["suggestedHumanReadableName"] = name + "_1_11111111-2222-3333-4444-555555555555.png"
        self.assertEqual(set(self.read(entry)), self.names)
        for source, key, value in (
            (entry, "testIdentifier", "Other/testSyntheticLayouts()"),
            (entry, "attachments", files[1:]), (entry, "attachments", files + [first]),
            (first, "suggestedHumanReadableName", "iphone-light-generator.png"),
            (first, "suggestedHumanReadableName", files[1]["suggestedHumanReadableName"]),
            (first, "suggestedHumanReadableName", name + "_extra.png"),
            (first, "exportedFileName", "../image-0.png"), (first, "exportedFileName", "IMAGE-1.png"),
            (first, "isAssociatedWithFailure", True),
        ):
            with self.subTest(key=key), patch.dict(source, {key: value}), self.assertRaises(ValueError):
                self.read(entry)
        with self.assertRaises(ValueError):
            self.read(entry, entry)
        extra = self.root / "extra"
        extra.write_bytes(b"extra")
        with self.assertRaises(ValueError):
            self.read(entry)

    def test_rejected_attachment_storage_is_never_published(self):
        entry = self.manifest()
        path = self.root / "image-0.png"
        other = self.root / "image-1.png"
        for size in (0, review.MAX_BYTES + 1):
            path.write_bytes(bytes(size))
            with self.assertRaises(ValueError):
                self.read(entry)
        path.unlink()
        for link in (os.symlink, os.link):
            link(other, path)
            with self.assertRaises(ValueError):
                self.read(entry)
            path.unlink()

    def test_one_activity_binds_exact_pixels_names_destination_and_attempt(self):
        images = self.read(self.manifest())
        digest = hashlib.sha256((self.context + "\n").encode())
        for name in sorted(images):
            digest.update((name + "\n").encode())
            digest.update(hashlib.sha256(images[name]).digest())
        receipt = {"title": "Synthetic layouts " + digest.hexdigest()}
        run = {"activities": [receipt]}
        report = {"testIdentifier": review.CASE, "testRuns": [run]}
        review.verify_receipt(report, self.context, images)
        for source, key, value in (
            (report, "testIdentifier", "Other"), (report, "testRuns", []),
            (report, "testRuns", [run, run]), (run, "activities", []),
            (run, "activities", [receipt, receipt]), (run, "testIdentifier", "Other"),
            (receipt, "title", "Synthetic layouts stale"),
            (run, "activities", [{"title": "Other", "metadata": receipt}]),
            (run, "activities", [{"title": "Other", "testIdentifier": "Other", "childActivities": [receipt]}]),
        ):
            with self.subTest(key=key), patch.dict(source, {key: value}), self.assertRaises(ValueError):
                review.verify_receipt(report, self.context, images)
        with self.assertRaises(ValueError):
            review.verify_receipt(report, "other-attempt-or-device", images)
        a, b = sorted(images)[:2]
        images[a], images[b] = images[b], images[a]
        with self.assertRaises(ValueError):
            review.verify_receipt(report, self.context, images)

    def test_bounds_separate_device_and_sheet_from_full_views(self):
        for name, size in (
            ("iphone-light-vault", (1206, 2334)), ("ipad-dark-detail-api", (2064, 2664)),
            ("ipad-dark-editor-ssh", (1080, 1240)), ("iphone-light-two-step", (1206, 2268)),
        ):
            review.check_size(name, *size)
            for bad in ((1, 1), (2064, 2752), (1206, 2622), (size[1], size[0])):
                with self.subTest(name=name, size=bad), self.assertRaises(ValueError):
                    review.check_size(name, *bad)
        with self.assertRaises(ValueError):
            review.check_size("iphone-light-vault", 2064, 2664)
        for screen in ("generator", "other", "settings-secret"):
            with self.assertRaises(ValueError):
                review.check_size("iphone-light-" + screen, 1206, 2334)

    def test_full_screen_large_type_and_two_step_sheet_cannot_be_substituted(self):
        for form, large, sheet in (
            ("iphone", (1206, 2334), (1122, 1980)), ("ipad", (2064, 2664), (1080, 1240)),
        ):
            review.check_size(form + "-dark-large-type", *large)
            review.check_size(form + "-light-two-step", *sheet)
            with self.assertRaises(ValueError):
                review.check_size(form + "-dark-large-type", *sheet)
        with self.assertRaises(ValueError):
            review.check_size("ipad-light-two-step", 2064, 2664)

    def test_opaque_content_is_reencoded_without_metadata(self):
        width, height = 160, 200
        pixels = b"\xff\xff\xff\xff" * (width * height)
        for bad in (pixels, pixels[:-1], bytes(len(pixels))):
            with self.assertRaises(ValueError):
                review.encode("iphone-light-vault", width, height, bad)
        row = b"\x00\x00\x00\xff" * 40 + b"\xff\xff\xff\xff" * 120
        png = review.encode("iphone-light-vault", width, height, row * height)
        self.assertEqual(png[:8], review.PNG)
        self.assertEqual(png[12:16], b"IHDR")
        self.assertEqual(png[37:41], b"IDAT")
        length, = struct.unpack(">I", png[33:37])
        self.assertEqual(zlib.decompress(png[41:41 + length]), (b"\x00" + row) * height)
        self.assertEqual(png[45 + length:], b"\0\0\0\0IEND\xaeB\x60\x82")
        with self.assertRaises(ValueError):
            review.encode("iphone-dark-vault", width, height, row * height)
        dark = b"\0\0\0\xff" * 120 + b"\xff\xff\xff\xff" * 40
        self.assertTrue(review.encode("iphone-dark-vault", width, height, dark * height))
        with self.assertRaises(ValueError):
            review.encode("iphone-dark-generator", width, height, dark * height)

    def test_a_title_or_sidebar_alone_cannot_stand_in_for_visible_content(self):
        width, height = 160, 200
        white = b"\xff\xff\xff\xff" * width
        black = b"\0\0\0\xff" * width
        with self.assertRaises(ValueError):
            review.encode("iphone-light-vault", width, height, black * 20 + white * 180)
        left = black[:160] + white[160:]
        with self.assertRaises(ValueError):
            review.encode("ipad-light-detail-card", width, height, left * height)
        mixed = left[:-80] + black[:80]
        self.assertTrue(review.encode("ipad-light-detail-card", width, height, mixed * height))

    def test_ipad_detail_content_must_change_independently_of_the_sidebar(self):
        width, height = 160, 200
        light = b"\xff\xff\xff\xff"
        dark = b"\0\0\0\xff"
        for style, background, ink in (("light", light, dark), ("dark", dark, light)):
            seen = set()
            prefix = "ipad-" + style + "-"
            side = ink * 20 + background * 60
            other = background * 30 + ink * 20 + background * 30
            empty = background * 80
            title = ink * 20 + background * 60
            alternate = background * 40 + ink * 20 + background * 20
            first = (side + title) * height
            repeated = (other + title) * height
            review.verify_column(prefix + "detail-login", width, height, first, seen)
            self.assertTrue(review.encode(prefix + "detail-api", width, height, repeated))
            with self.assertRaises(ValueError):
                review.verify_column(prefix + "detail-api", width, height, repeated, seen)
            review.verify_column(prefix + "detail-api", width, height, (other + alternate) * height, seen)
            with self.assertRaises(ValueError):
                review.verify_column(prefix + "vault", width, height, first, seen)
            blank = (side + empty) * 100 + (side + title) * 100
            with self.assertRaises(ValueError):
                review.verify_column(prefix + "detail-ssh", width, height, blank, seen)
            review.verify_column(prefix + "vault", width, height, blank, seen)
            with self.assertRaises(ValueError):
                review.encode(prefix + "detail-card", width, height, (empty + title) * height)
            self.assertEqual(len(seen), 3)

    def test_malformed_or_oversized_inputs_never_reach_the_decoder(self):
        with patch.object(review.subprocess, "run") as decoder:
            for invalid in (
                b"not a png", review.PNG, review.PNG + b"\0\0\0\rIHDR" + bytes(8),
                review.PNG + b"\0\0\0\rIHDR" + struct.pack(">II", 2064, 2664)
                + bytes(review.MAX_BYTES) + review.chunk(b"IEND", b""),
                review.PNG + b"\0\0\0\rIHDR" + bytes(8) + review.chunk(b"IEND", b""),
            ):
                with self.assertRaises(ValueError):
                    review.reencode("decoder", "ipad-light-vault", invalid, set())
            decoder.assert_not_called()

    def test_cleanup_follows_even_failed_boot_or_build(self):
        identifier = "11111111-1111-1111-1111-111111111111"
        for boot_error in (None, subprocess.TimeoutExpired("bootstatus", 180)):
            with patch.object(review.ios, "simctl", side_effect=[boot_error, None]) as simctl:
                with self.assertRaises((ValueError, subprocess.TimeoutExpired)):
                    with review.booted(identifier):
                        raise ValueError("build failed")
                self.assertEqual(simctl.call_args.args, ("shutdown", identifier))
                self.assertEqual(simctl.call_count, 2)

    def test_partial_replaced_or_unlisted_output_is_rejected(self):
        receipts = {}
        for name in self.names | review.inventory("ipad"):
            path = self.root / (name + ".png")
            path.write_bytes(name.encode())
            receipts[path.name] = hashlib.sha256(path.read_bytes()).digest()
        review.verify_output(self.root, receipts)
        extra = self.root / "unrelated.png"
        extra.touch()
        with self.assertRaises(ValueError):
            review.verify_output(self.root, receipts)
        extra.unlink()
        path.write_bytes(b"replaced")
        with self.assertRaises(ValueError):
            review.verify_output(self.root, receipts)
        other = next(item for item in self.root.iterdir() if item != path)
        path.write_bytes(other.read_bytes())
        receipts[path.name] = receipts[other.name]
        with self.assertRaises(ValueError):
            review.verify_output(self.root, receipts)
        path.unlink()
        del receipts[path.name]
        with self.assertRaises(ValueError):
            review.verify_output(self.root, receipts)
