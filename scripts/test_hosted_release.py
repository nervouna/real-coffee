import base64
import hashlib
import json
import os
import plistlib
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import hosted_release as release
from hosted_release import command as native_command


TAG = "v0.1.0-m7.39"
COMMIT = "1" * 40
MAIN = "2" * 40
FEED = "3" * 40
DMG = "RealCoffee-0.1.0-macos-arm64.dmg"
ZIP = "real-coffee-extension-0.1.0.zip"
SIGNATURE = base64.b64encode(b"s" * 64).decode()
PUBLIC_KEY = base64.b64encode(b"k" * 32).decode()
REPO = "nervouna/real-coffee"
URL = f"https://github.com/{REPO}/releases/download/{TAG}/"


def digest(data):
    return hashlib.sha256(data).hexdigest()


class ReleaseEventTests(unittest.TestCase):
    def setUp(self):
        self.event = {
            "repository": {"full_name": REPO},
            "inputs": {"tag": TAG, "commit": COMMIT},
        }
        self.env = {
            "GITHUB_REPOSITORY": REPO,
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_SHA": MAIN,
            "GITHUB_EVENT_PATH": "event.json",
            "RUNNER_OS": "macOS",
            "RUNNER_ENVIRONMENT": "github-hosted",
        }

    def request(self, **changes):
        with (
            patch.dict(os.environ, {**self.env, **changes}),
            patch.object(Path, "read_text", return_value=json.dumps(self.event)),
        ):
            return release.request()

    def test_manual_verification_only_accepts_the_official_main(self):
        self.assertEqual(self.request(), (TAG, COMMIT, MAIN))
        for field, value in (
            ("GITHUB_REPOSITORY", "other/repo"),
            ("GITHUB_EVENT_NAME", "push"),
            ("GITHUB_REF", "refs/heads/appcast"),
            ("RUNNER_ENVIRONMENT", "self-hosted"),
            ("RUNNER_OS", "Linux"),
        ):
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.request(**{field: value})
        self.event["repository"]["full_name"] = "other/repo"
        with self.assertRaises(ValueError):
            self.request()

    def test_tag_and_commit_cannot_select_options_or_commands(self):
        for tag, commit in (("--deliver", COMMIT), ("v1/other", COMMIT), ("v1\n", COMMIT),
                            (TAG, "main"), (TAG, COMMIT[:7]), (TAG, COMMIT + "\n")):
            with self.subTest(tag=tag, commit=commit), self.assertRaises(ValueError):
                self.event["inputs"] = {"tag": tag, "commit": commit}
                self.request()

    def test_stale_manual_checkout_cannot_verify_a_release(self):
        with (
            patch.dict(os.environ, self.env),
            patch.object(release.hosted, "git", side_effect=[f"https://github.com/{REPO}", COMMIT]),
            self.assertRaises(ValueError),
        ):
            release.checkout()

    def test_only_the_fixed_fixture_runs_on_the_same_repository_pr(self):
        self.env["GITHUB_EVENT_NAME"] = "pull_request"
        self.env["GITHUB_REF"] = "refs/pull/42/merge"
        self.event["pull_request"] = {
            "base": {"ref": "main", "sha": MAIN},
            "head": {"repo": {"full_name": REPO}, "ref": "656-hosted-release-verification"},
        }
        self.event["inputs"] = {"tag": "--deliver", "commit": "other"}
        self.assertEqual(self.request(), (TAG, "961a6b01f6a16aa475ab5d7e504df9c613ae69d9", MAIN))
        with patch.dict(self.event["pull_request"]["head"], {"ref": "other"}), self.assertRaises(ValueError):
            self.request()
        self.event["pull_request"]["head"]["repo"]["full_name"] = "other/repo"
        with self.assertRaises(ValueError):
            self.request()


class PublishedReleaseTests(unittest.TestCase):
    def setUp(self):
        self.files = {DMG: b"image", ZIP: b"archive"}
        self.output = "ok   build 309\n"
        for name in (DMG, ZIP):
            value = digest(self.files[name])
            self.files[name + ".sha256"] = f"{value}  {name}\n".encode()
            self.output += f"ok   checksum {name} {value}\n"
        self.files[DMG + ".sparkle"] = f'sparkle:edSignature="{SIGNATURE}" length="5"\n'.encode()
        self.metadata = {
            "id": 9,
            "tag_name": TAG,
            "target_commitish": COMMIT,
            "draft": False,
            "prerelease": True,
            "published_at": "2026-12-27T01:49:15Z",
            "assets": [
                {
                    "name": name,
                    "id": index,
                    "size": len(data),
                    "digest": "sha256:" + digest(data),
                    "browser_download_url": URL + name,
                    "state": "uploaded",
                    "updated_at": "2026-12-27T01:49:14Z",
                }
                for index, (name, data) in enumerate(self.files.items(), 1)
            ],
        }
        self.feed = f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><item><title>{TAG}</title><sparkle:version>309</sparkle:version>
<sparkle:channel>prerelease</sparkle:channel>
<enclosure url="{URL}{DMG}" length="5" type="application/octet-stream" sparkle:edSignature="{SIGNATURE}"/>
</item></channel></rss>""".encode()
        self.ref = FEED
        self.commit = COMMIT
        self.calls = []
        self.temp = None
        self.verifier_status = 0
        self.invalid_signature = False
        self.during_verification = None

    def git(self, *args):
        answers = {
            ("rev-parse", "--is-shallow-repository"): "false",
            ("rev-parse", f"refs/tags/{TAG}"): COMMIT,
            ("rev-parse", f"refs/tags/{TAG}^{{commit}}"): self.commit,
            ("rev-parse", "refs/remotes/origin/appcast"): FEED,
            ("merge-base", "--is-ancestor", COMMIT, MAIN): "",
            ("rev-list", "--count", COMMIT): "309",
        }
        return answers[args]

    def refs(self, expected):
        self.assertEqual(expected["refs/heads/main"], MAIN)
        self.assertEqual(expected[f"refs/tags/{TAG}"], COMMIT)
        if expected["refs/heads/appcast"] != self.ref:
            raise ValueError("Appcast moved")

    def command(self, *args, **kwargs):
        self.calls.append(args)
        if args[0] == "git":
            if args[2] == f"{MAIN}:apple/RealCoffeeApp/Info.plist":
                return plistlib.dumps({"SUPublicEDKey": PUBLIC_KEY, "SUFeedURL": release.FEED_URL})
            self.assertEqual(args[2], f"{FEED}:appcast.xml")
            return self.feed
        if args[0] == "curl":
            self.assertEqual(args[-1], release.FEED_URL)
            return self.published
        if args[:2] == ("gh", "api"):
            self.assertEqual(args[-1], f"repos/{REPO}/releases/tags/{TAG}")
            return json.dumps(self.metadata).encode()
        if args[:3] == ("gh", "release", "download"):
            self.assertEqual(args[3:6], (TAG, "--repo", REPO))
            self.temp = Path(args[args.index("--dir") + 1])
            for name, data in self.files.items():
                (self.temp / name).write_bytes(data)
            return b""
        if args[3] == "scripts/verify-release.sh":
            self.assertEqual(args[4:], (TAG,))
            if self.verifier_status:
                raise subprocess.CalledProcessError(self.verifier_status, args)
            if self.during_verification:
                self.during_verification()
            return self.output.encode()
        self.assertEqual(args[3:5], ("swift", "scripts/verify_sparkle.swift"))
        self.assertEqual(Path(args[5]).read_bytes(), b"image")
        self.assertEqual(kwargs["data"], f"{PUBLIC_KEY}\n{SIGNATURE}\n".encode())
        if self.invalid_signature:
            if sys.platform == "darwin":
                return native_command(*args, **kwargs)
            raise subprocess.CalledProcessError(1, args)
        return b""

    def check(self, published=None):
        self.published = self.feed if published is None else published
        with (
            patch.object(release, "command", self.command),
            patch.object(release.hosted, "git", self.git),
            patch.object(release.hosted, "require_remote_refs", self.refs),
            patch.object(release, "checkout"),
            patch.object(release.hosted, "report") as report,
        ):
            try:
                release.verify(TAG, COMMIT, MAIN)
            finally:
                if self.temp is not None:
                    self.assertFalse(self.temp.exists())
        return [call.args[0] for call in report.call_args_list]

    def test_records_verified_assets_build_and_revision_without_delivery(self):
        lines = "\n".join(self.check())
        for expected in (TAG, COMMIT, FEED, "309", digest(b"image"), digest(b"archive"), "Sparkle"):
            self.assertIn(expected, lines)
        self.assertEqual(sum(args[:2] == ("gh", "api") for args in self.calls), 2)
        self.assertFalse(any("--deliver" in args or "ssh" in args for args in self.calls))

    def test_wrong_tag_target_or_release_state_fails_before_download(self):
        for field, value in (("tag_name", "other"), ("target_commitish", MAIN),
                             ("draft", True), ("prerelease", False)):
            with self.subTest(field=field), patch.dict(self.metadata, {field: value}), self.assertRaises(ValueError):
                self.check()
        self.commit = MAIN
        with self.assertRaises(ValueError):
            self.check()
        self.assertFalse(any("scripts/verify-release.sh" in args for args in self.calls))

    def test_unknown_duplicate_private_or_redirected_assets_are_refused(self):
        for field, value in (("name", "release.IPA"), ("name", ZIP), ("id", 2),
                             ("browser_download_url", "https://other.invalid/file"), ("state", "new"),
                             ("digest", None), ("size", 0)):
            with self.subTest(field=field), patch.dict(self.metadata["assets"][0], {field: value}):
                with self.assertRaises(ValueError):
                    self.check()

    def test_changed_bytes_or_unverified_digests_fail(self):
        for name in tuple(self.files):
            with self.subTest(name=name), patch.dict(self.files, {name: b"x" * len(self.files[name])}):
                with self.assertRaises(ValueError):
                    self.check()
        self.output = self.output.replace(digest(b"archive"), "1" * 64)
        with self.assertRaises(ValueError):
            self.check()

    def test_wrong_build_and_missing_verifier_evidence_are_refused(self):
        for output in ("", self.output.replace("309", "310"), self.output + "ok   build 309\n"):
            with self.subTest(output=output), patch.object(self, "output", output), self.assertRaises(ValueError):
                self.check()

    def test_replacement_during_verification_fails_even_for_identical_bytes(self):
        def replace():
            self.metadata["assets"][0]["id"] = 700

        self.during_verification = replace
        with self.assertRaises(ValueError):
            self.check()

    def test_moved_appcast_and_stale_public_copy_are_refused(self):
        with self.assertRaises(ValueError):
            self.check(b"<rss/>")

        def move():
            self.ref = "4" * 40

        self.during_verification = move
        with self.assertRaises(ValueError):
            self.check()

    def test_missing_or_duplicate_matching_item_is_refused(self):
        item = self.feed.split(b"<channel>")[1].split(b"</channel>")[0]
        original = self.feed
        for copies in (0, 2):
            with self.subTest(copies=copies), self.assertRaises(ValueError):
                self.feed = original.replace(item, item * copies)
                self.check()

    def test_wrong_feed_identity_size_channel_signature_or_multiple_enclosures(self):
        original = self.feed
        for old, new in (
            (TAG.encode(), b"old-tag"), (b"309", b"308"), (b'length="5"', b'length="50"'),
            (b"prerelease", b"stable"), (b"github.com", b"other.invalid"),
            (SIGNATURE.encode(), b"other"), (b"</item>", b"<enclosure/></item>"),
            (b"<enclosure ", b'<enclosure sparkle:version="310" '),
        ):
            with self.subTest(field=old), self.assertRaises(ValueError):
                self.feed = original.replace(old, new)
                self.check()

    def test_replaced_checksum_sidecar_cannot_disagree_with_verified_zip(self):
        data = self.files[DMG + ".sha256"]
        self.files[ZIP + ".sha256"] = data
        entry, = (item for item in self.metadata["assets"] if item["name"] == ZIP + ".sha256")
        entry.update(size=len(data), digest="sha256:" + digest(data))
        with self.assertRaises(ValueError):
            self.check()

    def test_malformed_signature_sidecar_fails_even_with_matching_metadata(self):
        data = b'sparkle:edSignature="YQ==" length="5"\n'
        self.files[DMG + ".sparkle"] = data
        self.metadata["assets"][-1].update(size=len(data), digest="sha256:" + digest(data))
        with self.assertRaises(ValueError):
            self.check()

    def test_invalid_signature_is_rejected_and_cleaned_up(self):
        self.invalid_signature = True
        with self.assertRaises(subprocess.CalledProcessError) as failed:
            self.check()
        self.assertEqual(failed.exception.returncode, 1)

    def test_verifier_failure_and_timeout_preserve_child_exit_status(self):
        for code in (19, 124):
            with (
                self.subTest(code=code),
                patch.object(self, "verifier_status", code),
                patch.object(release, "request", return_value=(TAG, COMMIT, MAIN)),
                patch.object(release, "checkout"),
                patch.object(release, "command", self.command),
                patch.object(release.hosted, "git", self.git),
                patch.object(release.hosted, "require_remote_refs", self.refs),
                patch("sys.stderr"),
            ):
                self.assertEqual(release.main(), code)
                self.assertIsNone(self.temp)
