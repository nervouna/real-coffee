import atexit
import base64
import functools
import hashlib
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

SCRIPTS_DIR = pathlib.Path(__file__).resolve().parent
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
DMG = "RealCoffee-0.1.0-macos-arm64.dmg"
PUBLISHED_AT = "2026-12-09T10:54:55Z"
SHORT = "0.1.0"
FAKE_KEY = base64.b64encode(b"k" * 32).decode()

FAKE_GH = """#!/usr/bin/env bash
echo "gh $*" >> "$FAKE_LOG"
if [[ "$1 $2" == "release view" ]]; then
  cat "$FAKE_RELEASE_JSON"
  exit 0
fi
if [[ "$1 $2" == "release download" ]]; then
  patterns=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir) dest="$2"; shift ;;
      --pattern) patterns+=("$2"); shift ;;
    esac
    shift
  done
  for pattern in "${patterns[@]}"; do
    for file in "$FAKE_RELEASE"/$pattern; do
      [[ -e "$file" ]] && cp "$file" "$dest"/
    done
  done
  exit 0
fi
exit 1
"""

FAKE_HDIUTIL = """#!/usr/bin/env bash
echo "hdiutil $1" >> "$FAKE_LOG"
if [[ "$1" == attach ]]; then
  while [[ $# -gt 0 ]]; do
    if [[ "$1" == -mountpoint ]]; then mountpoint="$2"; fi
    shift
  done
  mkdir -p "$mountpoint/RealCoffee.app/Contents"
  FAKE_SHORT_LINE=""
  if [[ "${FAKE_SHORT-unset}" != unset ]]; then
    FAKE_SHORT_LINE="<key>CFBundleShortVersionString</key><string>$FAKE_SHORT</string>"
  fi
  cat > "$mountpoint/RealCoffee.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleVersion</key><string>$FAKE_BUILD</string>
$FAKE_SHORT_LINE
<key>SUPublicEDKey</key><string>$FAKE_PUBKEY</string>
</dict></plist>
PLIST
  exit 0
fi
if [[ "$1" == detach ]]; then
  rm -rf "$2/RealCoffee.app"
  exit 0
fi
exit 1
"""

FAKE_VERIFY_RELEASE = """#!/usr/bin/env bash
echo "verify-release $*" >> "$FAKE_LOG"
if [[ -n "${FAKE_VERIFY_FAIL:-}" ]]; then
  echo "FAIL stapler validate" >&2
  exit 1
fi
printf 'ok   checksum %s %s\\n' "$FAKE_DMG_NAME" "$FAKE_VERIFIED_SHA"
"""

FAKE_SWIFT = """#!/usr/bin/env python3
import base64, hashlib, os, sys
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write("swift\\n")
_, key, signature, dmg = sys.argv[1:]
with open(dmg, "rb") as handle:
    expected = base64.b64encode(hashlib.sha256(key.encode() + handle.read()).digest()).decode()
sys.exit(0 if signature == expected else 1)
"""

RACING_GIT = """#!/usr/bin/env bash
if [[ "$1" == -C && "$3" == push ]]; then
  echo "git $*" >> "$FAKE_LOG"
  remote=("$FAKE_REAL_GIT" --git-dir="$FAKE_REMOTE")
  blob="$(printf 'other\\n' | "${remote[@]}" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\\tappcast.xml\\n' "$blob" | "${remote[@]}" mktree)"
  if tip="$("${remote[@]}" rev-parse --verify --quiet refs/heads/appcast)"; then
    other="$("${remote[@]}" commit-tree "$tree" -p "$tip" -m other)"
  else
    other="$("${remote[@]}" commit-tree "$tree" -m other)"
  fi
  "${remote[@]}" update-ref refs/heads/appcast "$other"
fi
exec "$FAKE_REAL_GIT" "$@"
"""

KEYGEN_SWIFT = """import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
let message = FileManager.default.contents(atPath: CommandLine.arguments[1])!
print(key.publicKey.rawRepresentation.base64EncodedString())
print(try! key.signature(for: message).base64EncodedString())
"""


def fake_signature(key: str, data: bytes) -> str:
    return base64.b64encode(hashlib.sha256(key.encode() + data).digest()).decode()


@functools.cache
def real_signer_dir() -> pathlib.Path | None:
    if shutil.which("swift") is None:
        return None
    path = pathlib.Path(tempfile.mkdtemp(prefix="publish-appcast-keygen."))
    atexit.register(shutil.rmtree, path, True)
    (path / "keygen.swift").write_text(KEYGEN_SWIFT, encoding="utf-8")
    (path / "probe").write_bytes(b"probe")
    try:
        res = subprocess.run(
            ["swift", str(path / "keygen.swift"), str(path / "probe")],
            capture_output=True,
            text=True,
            timeout=300,
        )
    except subprocess.TimeoutExpired:
        return None
    return path if res.returncode == 0 else None


def real_signature(data: bytes) -> tuple[str, str]:
    path = real_signer_dir()
    message = path / "message"
    message.write_bytes(data)
    res = subprocess.run(
        ["swift", str(path / "keygen.swift"), str(message)],
        capture_output=True,
        text=True,
        check=True,
        timeout=300,
    )
    key, signature = res.stdout.split()
    return key, signature


class Harness(unittest.TestCase):
    fake_verifier = True

    def git(self, *args: str, check: bool = True) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["git", *args], capture_output=True, text=True, env=self.env, check=check
        )

    def setUp(self) -> None:
        self.tmp_obj = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp_obj.cleanup)
        self.tmp = pathlib.Path(self.tmp_obj.name).resolve()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        tools = [("gh", FAKE_GH), ("hdiutil", FAKE_HDIUTIL)]
        if self.fake_verifier:
            tools.append(("swift", FAKE_SWIFT))
        for name, body in tools:
            self.write_exec(self.bin / name, body)
        self.release = self.tmp / "release"
        self.release.mkdir()
        self.log = self.tmp / "log"
        self.log.write_text("")
        self.release_json = self.tmp / "release.json"
        self.remote = self.tmp / "remote.git"
        self.repo = self.tmp / "repo"
        scripts = self.repo / "scripts"
        scripts.mkdir(parents=True)
        for name in ("publish-appcast.sh", "deadline"):
            shutil.copy2(SCRIPTS_DIR / name, scripts / name)
        self.script = scripts / "publish-appcast.sh"
        self.write_exec(scripts / "verify-release.sh", FAKE_VERIFY_RELEASE)
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": os.environ.get("HOME", str(self.tmp)),
            "TMPDIR": str(self.tmp),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_SSH_COMMAND": "false",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
            "FAKE_LOG": str(self.log),
            "FAKE_RELEASE": str(self.release),
            "FAKE_RELEASE_JSON": str(self.release_json),
            "FAKE_DMG_NAME": DMG,
            "FAKE_REMOTE": str(self.remote),
        }
        self.git("init", "--quiet", "--bare", str(self.remote))
        self.git("init", "--quiet", str(self.repo))
        self.git("-C", str(self.repo), "remote", "add", "origin", str(self.remote))
        self.git("-C", str(self.repo), "commit", "--quiet", "--allow-empty", "-m", "base")

    def write_exec(self, path: pathlib.Path, body: str) -> None:
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def sign(self, data: bytes) -> tuple[str, str]:
        if self.fake_verifier:
            return FAKE_KEY, fake_signature(FAKE_KEY, data)
        return real_signature(data)

    def prepare(
        self,
        build: int,
        data: bytes | None = None,
        sparkle: str | None = None,
        list_sparkle: bool = True,
        write_sparkle: bool = True,
        key: str | None = None,
        short: str | None = SHORT,
    ) -> dict[str, str]:
        for path in self.release.iterdir():
            path.unlink()
        data = data if data is not None else f"dmg-{build}".encode()
        app_key, signature = self.sign(data)
        (self.release / DMG).write_bytes(data)
        if sparkle is None:
            sparkle = f'sparkle:edSignature="{signature}" length="{len(data)}"\n'
        if write_sparkle:
            (self.release / f"{DMG}.sparkle").write_text(sparkle, encoding="utf-8")
        names = [DMG, f"{DMG}.sha256"] + ([f"{DMG}.sparkle"] if list_sparkle else [])
        self.release_json.write_text(
            json.dumps({"publishedAt": PUBLISHED_AT, "assets": [{"name": n} for n in names]}),
            encoding="utf-8",
        )
        env = {
            "FAKE_BUILD": str(build),
            "FAKE_PUBKEY": key or app_key,
            "FAKE_VERIFIED_SHA": hashlib.sha256(data).hexdigest(),
        }
        if short is not None:
            env["FAKE_SHORT"] = short
        return env

    def run_script(self, tag: str, *args: str, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [str(self.script), tag, *args],
            capture_output=True,
            text=True,
            env={**self.env, **env},
            cwd=self.tmp,
            timeout=600,
        )

    def publish(self, tag: str, build: int, *args: str, **kwargs) -> subprocess.CompletedProcess:
        return self.run_script(tag, *args, **self.prepare(build, **kwargs))

    def tip(self) -> str:
        res = self.git(
            "--git-dir", str(self.remote), "rev-parse", "--verify", "--quiet", "refs/heads/appcast", check=False
        )
        return res.stdout.strip()

    def feed(self) -> str:
        return self.git("--git-dir", str(self.remote), "show", "refs/heads/appcast:appcast.xml").stdout

    def items(self, feed: str | None = None) -> list[ET.Element]:
        root = ET.fromstring(feed if feed is not None else self.feed())
        return root.find("channel").findall("item")

    def versions(self) -> list[int]:
        return [int(item.findtext(f"{SPARKLE}version")) for item in self.items()]

    def log_lines(self) -> list[str]:
        return self.log.read_text().splitlines()

    def assert_refused(self, res: subprocess.CompletedProcess, before: str, message: str) -> None:
        self.assertNotEqual(res.returncode, 0, res.stdout)
        self.assertIn(message, res.stderr)
        self.assertEqual(self.tip(), before)
        self.assertEqual(list(self.tmp.glob("publish-appcast.*")), [])
        self.assertEqual(
            [line for line in self.log_lines() if line.startswith("hdiutil")].count("hdiutil attach"),
            [line for line in self.log_lines() if line.startswith("hdiutil")].count("hdiutil detach"),
        )

    def assert_good_item(self, item: ET.Element, tag: str, build: int) -> None:
        data = (self.release / DMG).read_bytes()
        signature = (self.release / f"{DMG}.sparkle").read_text().split('"')[1]
        self.assertEqual(item.findtext("title"), tag)
        self.assertEqual(item.findtext("pubDate"), "Wed, 09 Dec 2026 10:54:55 GMT")
        self.assertEqual(item.findtext(f"{SPARKLE}version"), str(build))
        self.assertEqual(item.findtext(f"{SPARKLE}shortVersionString"), SHORT)
        self.assertEqual(item.findtext(f"{SPARKLE}channel"), "prerelease")
        self.assertEqual(item.findtext(f"{SPARKLE}minimumSystemVersion"), "14.0")
        enclosure = item.find("enclosure")
        self.assertEqual(
            enclosure.get("url"),
            f"https://github.com/nervouna/real-coffee/releases/download/{tag}/{DMG}",
        )
        self.assertEqual(enclosure.get("length"), str(len(data)))
        self.assertEqual(enclosure.get(f"{SPARKLE}edSignature"), signature)

    def assert_xmllint_accepts(self, feed: str) -> None:
        if shutil.which("xmllint") is None:
            return
        path = self.tmp / "feed.xml"
        path.write_text(feed, encoding="utf-8")
        res = subprocess.run(["xmllint", "--noout", str(path)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)


class PublishAppcastTest(Harness):
    def test_good_release_adds_one_item_on_a_new_branch_holding_only_the_feed(self) -> None:
        worktrees = self.git("-C", str(self.repo), "worktree", "list").stdout
        head = self.git("-C", str(self.repo), "rev-parse", "HEAD").stdout
        status = self.git("-C", str(self.repo), "status", "--porcelain").stdout
        res = self.publish("v0.1.0-m8.1", 42)
        self.assertEqual(res.returncode, 0, res.stderr)
        items = self.items()
        self.assertEqual(len(items), 1)
        self.assert_good_item(items[0], "v0.1.0-m8.1", 42)
        self.assert_xmllint_accepts(self.feed())
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "ls-tree", "--name-only", "appcast").stdout, "appcast.xml\n"
        )
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "rev-list", "--parents", "-n1", "appcast").stdout.split(),
            [self.tip()],
        )
        self.assertEqual(self.git("-C", str(self.repo), "worktree", "list").stdout, worktrees)
        self.assertEqual(self.git("-C", str(self.repo), "rev-parse", "HEAD").stdout, head)
        self.assertEqual(self.git("-C", str(self.repo), "status", "--porcelain").stdout, status)
        self.assertEqual(list(self.tmp.glob("publish-appcast.*")), [])

    def test_next_release_goes_on_top_of_the_previous_commit(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        first = self.tip()
        res = self.publish("v0.1.0-m8.2", 43)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.versions(), [43, 42])
        self.assert_good_item(self.items()[0], "v0.1.0-m8.2", 43)
        self.assertEqual(
            self.git("--git-dir", str(self.remote), "rev-list", "--parents", "-n1", "appcast").stdout.split(),
            [self.tip(), first],
        )
        self.assert_xmllint_accepts(self.feed())

    def test_feed_keeps_the_ten_newest_items(self) -> None:
        for build in range(1, 12):
            res = self.publish(f"v0.1.0-m8.{build}", build)
            self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.versions(), list(range(11, 1, -1)))

    def test_failed_verification_leaves_the_feed_unchanged(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        before = self.tip()
        self.log.write_text("")
        res = self.run_script("v0.1.0-m8.2", **self.prepare(43), FAKE_VERIFY_FAIL="1")
        self.assert_refused(res, before, "FAIL verify-release.sh v0.1.0-m8.2")
        self.assertFalse(any(line.startswith("gh release download") for line in self.log_lines()))

    def test_missing_sparkle_asset_is_named_before_verification(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        before = self.tip()
        self.log.write_text("")
        res = self.publish("v0.1.0-m8.2", 43, list_sparkle=False, write_sparkle=False)
        self.assert_refused(res, before, f"FAIL missing asset {DMG}.sparkle")
        self.assertFalse(any(line.startswith("verify-release") for line in self.log_lines()))

    def test_sparkle_asset_that_does_not_download_is_refused(self) -> None:
        res = self.publish("v0.1.0-m8.1", 42, write_sparkle=False)
        self.assert_refused(res, "", f"FAIL missing asset {DMG}.sparkle")

    def test_bad_signature_leaves_the_feed_unchanged(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        before = self.tip()
        data = b"dmg-43"
        bad = fake_signature(FAKE_KEY, b"other bytes")
        res = self.publish(
            "v0.1.0-m8.2", 43, data=data, sparkle=f'sparkle:edSignature="{bad}" length="{len(data)}"\n'
        )
        self.assert_refused(res, before, "FAIL Sparkle signature of")

    def test_malformed_sparkle_line_is_refused_before_the_verifier(self) -> None:
        data = b"dmg-42"
        good = fake_signature(FAKE_KEY, data)
        for sparkle, message in (
            (f'sparkle:edSignature="{good}" length="{len(data) + 1}"\n', "FAIL length"),
            (f'sparkle:edSignature="{good}" length="{len(data)}"\nextra\n', "is not one line"),
            (f'sparkle:edSignature="{good}\\"/>" length="{len(data)}"\n', "is malformed"),
            (f'sparkle:edSignature="" length="{len(data)}"\n', "is malformed"),
            ("", "is not one line"),
        ):
            with self.subTest(sparkle=sparkle):
                self.log.write_text("")
                res = self.publish("v0.1.0-m8.1", 42, data=data, sparkle=sparkle)
                self.assert_refused(res, "", message)
                self.assertNotIn("swift", self.log_lines())

    def test_app_without_a_usable_short_version_is_refused(self) -> None:
        for short in (None, "", "0.1.\u00e9"):
            with self.subTest(short=short):
                res = self.publish("v0.1.0-m8.1", 42, short=short)
                self.assert_refused(res, "", "FAIL build number, short version and SUPublicEDKey")

    def test_build_not_above_the_newest_item_is_refused(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        before = self.tip()
        for build in (42, 41, 9):
            with self.subTest(build=build):
                res = self.publish("v0.1.0-m8.2", build)
                self.assert_refused(res, before, f"FAIL build {build} is not above the newest item's build 42")

    def test_dmg_other_than_the_one_verify_release_checked_is_refused(self) -> None:
        env = self.prepare(42)
        swapped = b"swapped dmg"
        _, signature = self.sign(swapped)
        (self.release / DMG).write_bytes(swapped)
        (self.release / f"{DMG}.sparkle").write_text(
            f'sparkle:edSignature="{signature}" length="{len(swapped)}"\n', encoding="utf-8"
        )
        self.log.write_text("")
        res = self.run_script("v0.1.0-m8.1", **env)
        self.assert_refused(res, "", f"FAIL {DMG} differs from the DMG verify-release.sh checked")
        self.assertNotIn("hdiutil attach", self.log_lines())

    def test_dry_run_prints_the_feed_and_pushes_nothing(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        before = self.tip()
        res = self.publish("v0.1.0-m8.2", 43, "--dry-run")
        self.assertEqual(res.returncode, 0, res.stderr)
        feed = res.stdout[res.stdout.index("<?xml"):]
        self.assertEqual(
            [int(item.findtext(f"{SPARKLE}version")) for item in self.items(feed)], [43, 42]
        )
        self.assert_xmllint_accepts(feed)
        self.assertEqual(self.tip(), before)

    def test_dry_run_on_a_new_feed_creates_no_branch(self) -> None:
        res = self.publish("v0.1.0-m8.1", 42, "--dry-run")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.tip(), "")

    def test_malformed_existing_feed_is_refused(self) -> None:
        for content in (b"<rss><channel>", b"<feed/>", b"<rss><channel><item><title>x</title></item></channel></rss>"):
            with self.subTest(content=content):
                blob = subprocess.run(
                    ["git", "--git-dir", str(self.remote), "hash-object", "-w", "--stdin"],
                    input=content,
                    capture_output=True,
                    env=self.env,
                    check=True,
                ).stdout.decode().strip()
                tree = subprocess.run(
                    ["git", "--git-dir", str(self.remote), "mktree"],
                    input=f"100644 blob {blob}\tappcast.xml\n",
                    capture_output=True,
                    text=True,
                    env=self.env,
                    check=True,
                ).stdout.strip()
                commit = self.git("--git-dir", str(self.remote), "commit-tree", tree, "-m", "seed").stdout.strip()
                self.git("--git-dir", str(self.remote), "update-ref", "refs/heads/appcast", commit)
                res = self.publish("v0.1.0-m8.1", 42)
                self.assert_refused(res, commit, "FAIL existing feed")

    def test_unreadable_branch_is_refused(self) -> None:
        self.git("-C", str(self.repo), "remote", "set-url", "origin", str(self.tmp / "missing.git"))
        res = self.publish("v0.1.0-m8.1", 42)
        self.assert_refused(res, "", "FAIL appcast branch cannot be read")

    def racing(self) -> None:
        self.write_exec(self.bin / "git", RACING_GIT)
        self.env["FAKE_REAL_GIT"] = shutil.which("git", path=os.environ["PATH"])

    def test_concurrent_push_is_rejected_and_never_forced(self) -> None:
        self.assertEqual(self.publish("v0.1.0-m8.1", 42).returncode, 0)
        self.racing()
        res = self.publish("v0.1.0-m8.2", 43)
        other = self.tip()
        self.assert_refused(res, other, "FAIL push to the appcast branch was rejected")
        self.assertEqual(self.feed(), "other\n")
        pushes = [line for line in self.log_lines() if line.startswith("git ")]
        self.assertEqual(len(pushes), 1)
        self.assertNotIn("--force", pushes[0])
        self.assertNotIn(" +", pushes[0])
        self.assertNotIn(":+", pushes[0])

    def test_branch_created_concurrently_on_first_use_is_not_overwritten(self) -> None:
        self.racing()
        res = self.publish("v0.1.0-m8.1", 42)
        other = self.tip()
        self.assertNotEqual(other, "")
        self.assert_refused(res, other, "FAIL push to the appcast branch was rejected")
        self.assertEqual(self.feed(), "other\n")


@unittest.skipUnless(real_signer_dir(), "Swift CryptoKit is not available")
class RealSignatureTest(Harness):
    fake_verifier = False

    def test_signature_by_the_app_key_is_accepted(self) -> None:
        res = self.publish("v0.1.0-m8.1", 42)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(f"ok   Sparkle signature {DMG}", res.stdout)
        self.assert_good_item(self.items()[0], "v0.1.0-m8.1", 42)

    def test_signature_from_another_key_is_refused(self) -> None:
        other_key, _ = real_signature(b"anything")
        res = self.publish("v0.1.0-m8.1", 42, key=other_key)
        self.assert_refused(res, "", f"FAIL Sparkle signature of {DMG} does not verify")

    def test_signature_over_other_bytes_is_refused(self) -> None:
        data = b"dmg-42"
        key, signature = real_signature(b"dmg-41")
        res = self.publish(
            "v0.1.0-m8.1",
            42,
            data=data,
            key=key,
            sparkle=f'sparkle:edSignature="{signature}" length="{len(data)}"\n',
        )
        self.assert_refused(res, "", f"FAIL Sparkle signature of {DMG} does not verify")


if __name__ == "__main__":
    unittest.main()
