import hashlib
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import apple_live
import mac_website_icons as mac
import website_icons as icons


class WebsiteIconEvidenceTests(unittest.TestCase):
    def test_mac_build_precedes_the_server_and_reuses_the_exact_fixture(self):
        environment = dict.fromkeys(("HOME", "PATH", "TMPDIR", "DEVELOPER_DIR"), "private")
        commands = []

        def invoke(review, command, root, env, *, pass_fds, failed, on_launch=None):
            self.assertEqual(review, icons.MAC)
            commands.append(command)
            if command[1] == "build-for-testing":
                serve.assert_not_called()
                self.assertEqual(env, environment)
                self.assertEqual(pass_fds, ())
                self.assertIsNone(failed)
                self.assertIsNone(on_launch)
                self.assertNotIn("-resultBundlePath", command)
                return
            serve.assert_called_once_with(binary, root, b"icon")
            serving.assert_not_called()
            on_launch()
            serving.assert_called_once_with(server)
            server.admitted.is_set.return_value = True
            self.assertEqual(pass_fds, (server.fileno(),))
            self.assertIs(failed, server.failed)
            self.assertEqual(env["TEST_RUNNER_RC_ICON_PORT"], str(server.server_address[1]))
            self.assertEqual(env["TEST_RUNNER_RC_ICON_DIGEST"], hashlib.sha256(b"icon").hexdigest())
            self.assertEqual(command[-2:], ["-resultBundlePath", root / "icons.xcresult"])

        with (
            tempfile.TemporaryDirectory() as directory,
            patch.dict(os.environ, environment),
            patch("website_icons.prepare") as prepare,
            patch("website_icons.seeded_server") as serve,
            patch("website_icons.run_xcode", invoke),
            patch("apple_live.serving") as serving,
            patch("mac_website_icons.hosted.report"),
            patch("apple_live.health", side_effect=apple_live.IsolationError) as health,
            patch("website_icons.export") as export,
        ):
            binary = Path(directory) / "private"
            prepare.return_value = (binary, None, b"icon")
            server = serve.return_value.__enter__.return_value
            server.stopping.return_value = False
            server.server_address = (apple_live.HOST, 12345)
            with self.assertRaises(apple_live.IsolationError):
                mac.main()
            health.assert_called_once_with(server)
            server.closing.set.assert_called_once()
            serving.return_value.__exit__.assert_called_once()
            serve.return_value.__exit__.assert_called_once()
            export.assert_not_called()
        build, test = commands
        self.assertEqual(build[:2], ["xcodebuild", "build-for-testing"])
        self.assertEqual(test[:2], ["xcodebuild", "test-without-building"])
        self.assertEqual(build[2:], test[2:-2])
        self.assertEqual(build[build.index("-destination") + 1], "platform=macOS,arch=arm64")
        self.assertEqual(build[build.index("-derivedDataPath") + 1], test[-1].parent / "DerivedData")
        self.assertIn("CODE_SIGNING_ALLOWED=NO", build)
        self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG MAC_WEBSITE_ICON_REVIEW", build)
        selected = [arg for arg in build if str(arg).startswith("-only-testing")]
        self.assertEqual(selected, [f"-only-testing:{icons.MAC.target}/{icons.MAC.case.removesuffix('()')}"])

    def test_mac_requires_one_native_destination_and_the_current_runtime(self):
        device = {"platform": "macOS", "architecture": "arm64", "osVersion": "26.5"}
        results = {"devices": [device], "testNodes": ["test"]}
        with patch("platform.mac_ver", return_value=("26.5", (), "arm64")):
            self.assertEqual(mac.test_nodes(results), ["test"])
            for devices in (
                [], [device, device], [dict(device, platform="iOS Simulator")],
                [dict(device, architecture="x86_64")], [dict(device, osVersion="25.0")],
            ):
                with self.subTest(devices=devices), self.assertRaises((apple_live.IsolationError, ValueError)):
                    mac.test_nodes(dict(results, devices=devices))

    def test_device_forms_cannot_cross_between_exports(self):
        for review, form in ((icons.MAC, "ipad"), (icons.MAC, "iphone"), (icons.IOS, "mac")):
            with self.assertRaises(apple_live.IsolationError):
                icons.export(review, None, None, [], form)

    def test_missing_extra_or_replaced_output_is_not_accepted(self):
        for review, names in (
            (icons.MAC, ("mac-list.png", "mac-detail.png")),
            (icons.IOS, ("iphone-list.png", "iphone-detail.png", "ipad-list.png", "ipad-detail.png")),
        ):
            with tempfile.TemporaryDirectory() as temp:
                output = Path(temp)
                for name in names:
                    with self.assertRaises(apple_live.IsolationError):
                        icons.verify_output(review, output)
                    (output / name).write_bytes(b"fixture")
                icons.verify_output(review, output)
                extra = output / "other.png"
                extra.write_bytes(b"other")
                with self.assertRaises(apple_live.IsolationError):
                    icons.verify_output(review, output)
                extra.unlink()
                replaced = output / names[0]
                replaced.unlink()
                replaced.symlink_to(output / names[1])
                with self.assertRaises(apple_live.IsolationError):
                    icons.verify_output(review, output)

    def test_reviews_only_accept_their_own_same_repository_pull_request(self):
        repository = apple_live.RUNNER["GITHUB_REPOSITORY"]
        for review, other in ((icons.MAC, icons.IOS), (icons.IOS, icons.MAC)):
            env = {
                "GITHUB_EVENT_NAME": "pull_request",
                "GITHUB_HEAD_REF": review.branch,
                "GITHUB_BASE_REF": "main",
                review.flag: "enabled",
            }
            head = {"ref": review.branch, "repo": {"full_name": repository}}
            base = {"ref": "main", "repo": {"full_name": repository}}
            event = {"pull_request": {"head": head, "base": base}}
            with patch.dict(os.environ, env):
                icons.require_request(review, event)
                for source, key, value in (
                    (os.environ, "GITHUB_EVENT_NAME", "push"),
                    (os.environ, "GITHUB_HEAD_REF", other.branch),
                    (os.environ, "GITHUB_BASE_REF", "other"),
                    (os.environ, review.flag, "disabled"),
                    (head, "ref", other.branch),
                    (base, "ref", "other"),
                    (head["repo"], "full_name", "fork/real-coffee"),
                    (base["repo"], "full_name", "fork/real-coffee"),
                ):
                    with self.subTest(key=key), patch.dict(source, {key: value}):
                        with self.assertRaises(apple_live.IsolationError):
                            icons.require_request(review, event)

    def test_one_passing_unit_case_from_the_expected_bundle_is_required(self):
        for review in (icons.MAC, icons.IOS):
            test = {"nodeType": "Test Case", "nodeIdentifier": review.case, "result": "Passed"}
            bundle = {"nodeType": "Unit test bundle", "name": review.target, "children": [test]}
            icons.verify_test(review, [bundle])
            for source, key, value in (
                (test, "nodeIdentifier", "Other/testVaultwardenIconsInListAndDetail()"),
                (test, "result", "Skipped"),
                (test, "children", {}),
                (test, "children", [{"nodeType": "Failure Message"}]),
                (bundle, "name", "OtherTests"),
                (bundle, "nodeType", "UI test bundle"),
                (bundle, "children", []),
                (bundle, "children", [test, test]),
            ):
                with self.subTest(key=key), patch.dict(source, {key: value}):
                    with self.assertRaises((apple_live.IsolationError, ValueError)):
                        icons.verify_test(review, [bundle])

    def test_only_unambiguous_success_attachments_from_the_correct_case_are_selected(self):
        for review in (icons.MAC, icons.IOS):
            item = {
                "suggestedHumanReadableName": "website-icon-list.png",
                "exportedFileName": "list.png",
                "isAssociatedWithFailure": False,
            }
            entry = {"testIdentifier": review.case, "attachments": [item]}
            self.assertEqual(icons.attachment(review, entry, "list"), "list.png")
            for source, key, value in (
                (entry, "testIdentifier", "Other/testVaultwardenIconsInListAndDetail()"),
                (entry, "attachments", [item, item]),
                (entry, "attachments", [item, dict(item, exportedFileName="LIST.png", suggestedHumanReadableName="other")]),
                (item, "isAssociatedWithFailure", True),
                (item, "suggestedHumanReadableName", "website-icon-list-unexpected.png"),
                (item, "suggestedHumanReadableName", "website-icon-detail.png"),
                (item, "exportedFileName", "../list.png"),
            ):
                with self.subTest(key=key), patch.dict(source, {key: value}):
                    with self.assertRaises((apple_live.IsolationError, ValueError)):
                        icons.attachment(review, entry, "list")
