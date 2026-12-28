import base64
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

import hosted

REPO = "nervouna/real-coffee"
FEED_URL = f"https://raw.githubusercontent.com/{REPO}/appcast/appcast.xml"
SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
FIXTURE = ("v0.1.0-m7.39", "961a6b01f6a16aa475ab5d7e504df9c613ae69d9")


@dataclass(frozen=True)
class Asset:
    identifier: int
    size: int
    digest: str
    updated: str


class VerificationError(ValueError):
    pass


def command(*args, data=None, timeout=60):
    return subprocess.run(args, input=data, capture_output=True, timeout=timeout, check=True).stdout


def request():
    event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
    if os.environ["GITHUB_REPOSITORY"] != REPO or event["repository"]["full_name"] != REPO:
        raise VerificationError("Unexpected repository")
    if os.environ["RUNNER_ENVIRONMENT"] != "github-hosted" or os.environ["RUNNER_OS"] != "macOS":
        raise VerificationError("Expected a GitHub-hosted Mac")
    kind = os.environ["GITHUB_EVENT_NAME"]
    if kind == "pull_request":
        pr = event["pull_request"]
        if pr["head"]["repo"]["full_name"] != REPO or pr["base"]["ref"] != "main":
            raise VerificationError("Unexpected fixture repository or base")
        if pr["head"]["ref"] != "656-hosted-release-verification":
            raise VerificationError("Unexpected fixture branch")
        tag, commit = FIXTURE
        return tag, commit, pr["base"]["sha"]
    if kind != "workflow_dispatch" or os.environ["GITHUB_REF"] != "refs/heads/main":
        raise VerificationError("Run the published verifier from main")
    tag = event["inputs"]["tag"]
    commit = event["inputs"]["commit"]
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", tag) or not re.fullmatch(r"[0-9a-f]{40}", commit):
        raise VerificationError("Expected a plain tag and full commit ID")
    return tag, commit, os.environ["GITHUB_SHA"]


def checkout():
    remote = f"https://github.com/{REPO}"
    if hosted.git("remote", "get-url", "origin") not in (remote, remote + ".git"):
        raise VerificationError("Unexpected checkout source")
    if os.environ["GITHUB_EVENT_NAME"] == "pull_request":
        hosted.revision()
        return
    commit = hosted.git("rev-parse", "HEAD")
    if commit != os.environ["GITHUB_SHA"]:
        raise VerificationError("Unexpected verifier commit")
    hosted.require_remote_refs({"refs/heads/main": commit})
    hosted.report(f"Run {os.environ['GITHUB_RUN_ID']} attempt {os.environ['GITHUB_RUN_ATTEMPT']} "
                  f"on {os.environ['RUNNER_OS']} {os.environ['RUNNER_ARCH']}")
    hosted.report(f"Tested workflow_dispatch commit {commit} tree {hosted.git('rev-parse', 'HEAD^{tree}')}")


def snapshot(tag, commit):
    body = command("gh", "api", "--hostname", "github.com", f"repos/{REPO}/releases/tags/{tag}")
    release = json.loads(body)
    if release["tag_name"] != tag or release["target_commitish"] != commit:
        raise VerificationError("Release metadata does not match the tag and commit")
    if release["draft"] is not False or release["prerelease"] is not True or not release["published_at"]:
        raise VerificationError("Expected a published pre-release")
    if type(release["id"]) is not int or release["id"] <= 0:
        raise VerificationError("Invalid release ID")

    assets = {}
    ids = set()
    for entry in release["assets"]:
        name = entry["name"]
        url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
        if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9._-]*", name) or name in assets:
            raise VerificationError("Invalid or duplicate asset name")
        if entry["browser_download_url"] != url or entry["state"] != "uploaded":
            raise VerificationError("Expected an uploaded asset for this release")
        if type(entry["id"]) is not int or entry["id"] <= 0 or entry["id"] in ids:
            raise VerificationError("Invalid or duplicate asset ID")
        if type(entry["size"]) is not int or entry["size"] <= 0 or not entry["updated_at"]:
            raise VerificationError("Invalid asset size or timestamp")
        if name.endswith((".sparkle", ".sha256")) and entry["size"] > 4096:
            raise VerificationError("Oversized release sidecar")
        if not re.fullmatch(r"sha256:[0-9a-f]{64}", entry["digest"] or ""):
            raise VerificationError("Missing SHA-256 digest")
        ids.add(entry["id"])
        assets[name] = Asset(entry["id"], entry["size"], entry["digest"][7:], entry["updated_at"])

    dmg, = (name for name in assets if name.endswith(".dmg"))
    archive, = (name for name in assets if name.endswith(".zip"))
    if set(assets) != {dmg, archive, dmg + ".sha256", archive + ".sha256", dmg + ".sparkle"}:
        raise VerificationError("Unexpected pre-release assets")
    return release["id"], assets, dmg, archive


def verify_existing(tag, build, assets, dmg, archive):
    result = command("scripts/deadline", "600", "--", "scripts/verify-release.sh", tag, timeout=640)
    lines = result.decode().splitlines()
    if [line for line in lines if line.startswith("ok   build ")] != [f"ok   build {build}"]:
        raise VerificationError("App build does not match the release commit")
    expected = [f"ok   checksum {name} {assets[name].digest}" for name in (dmg, archive)]
    if [line for line in lines if line.startswith("ok   checksum ")] != expected:
        raise VerificationError("Verified checksums do not match the release assets")


def download(tag, assets, directory):
    arguments = ["gh", "release", "download", tag, "--repo", REPO, "--dir", str(directory)]
    for name in assets:
        arguments.extend(["--pattern", name])
    command(*arguments, timeout=180)
    for name, asset in assets.items():
        path = directory / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size != asset.size:
            raise VerificationError("Missing or changed download")
        with path.open("rb") as data:
            if hashlib.file_digest(data, "sha256").hexdigest() != asset.digest:
                raise VerificationError("Downloaded bytes differ from the pinned digest")
        if name.endswith(".sha256"):
            expected = assets[name.removesuffix(".sha256")].digest.encode()
            if path.read_bytes().lower().split(maxsplit=1)[:1] != [expected]:
                raise VerificationError("Checksum sidecar does not match its archive")


def check_item(xml, tag, build, name, size, sidecar):
    if len(xml) > 1048576 or b"<!DOCTYPE" in xml:
        raise VerificationError("Unexpected appcast size or declaration")
    root = ET.fromstring(xml.decode("utf-8"))
    if root.tag != "rss":
        raise VerificationError("Expected an RSS appcast")
    channel, = root.findall("channel")
    url = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
    matched = []
    for item in channel.findall("item"):
        versions = [field.text for field in item.findall(SPARKLE + "version")]
        titles = [field.text for field in item.findall("title")]
        enclosures = item.findall("enclosure")
        if tag not in titles and build not in versions and not any(e.get("url") == url for e in enclosures):
            continue
        channels = [field.text for field in item.findall(SPARKLE + "channel")]
        if titles != [tag] or versions != [build] or channels != ["prerelease"]:
            raise VerificationError("Wrong appcast item")
        enclosure, = enclosures
        signature = enclosure.get(SPARKLE + "edSignature", "")
        if enclosure.get("url") != url or enclosure.get("length") != str(size):
            raise VerificationError("Appcast URL or length mismatch")
        if enclosure.get("type") != "application/octet-stream" or enclosure.get(SPARKLE + "version", build) != build:
            raise VerificationError("Invalid Sparkle enclosure")
        if len(base64.b64decode(signature, validate=True)) != 64:
            raise VerificationError("Invalid signature length")
        if sidecar != f'sparkle:edSignature="{signature}" length="{size}"\n'.encode():
            raise VerificationError("Appcast and detached signature disagree")
        matched.append(signature)
    signature, = matched
    return signature


def verify(tag, commit, main):
    tag_ref = f"refs/tags/{tag}"
    if hosted.git("rev-parse", "--is-shallow-repository") != "false":
        raise VerificationError("Full release history required")
    if hosted.git("rev-parse", f"{tag_ref}^{{commit}}") != commit:
        raise VerificationError("Release tag does not resolve to the supplied commit")
    hosted.git("merge-base", "--is-ancestor", commit, main)
    build = hosted.git("rev-list", "--count", commit)
    feed = hosted.git("rev-parse", "refs/remotes/origin/appcast")
    refs = {"refs/heads/main": main, "refs/heads/appcast": feed, tag_ref: hosted.git("rev-parse", tag_ref)}
    hosted.require_remote_refs(refs)
    info = plistlib.loads(command("git", "show", f"{main}:apple/RealCoffeeApp/Info.plist"))
    key = info["SUPublicEDKey"]
    if info["SUFeedURL"] != FEED_URL or len(base64.b64decode(key, validate=True)) != 32:
        raise VerificationError("Unexpected trusted feed configuration")
    xml = command("git", "show", f"{feed}:appcast.xml")
    release = snapshot(tag, commit)
    identifier, assets, dmg, archive = release
    verify_existing(tag, build, assets, dmg, archive)
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        download(tag, assets, directory)
        sidecar = (directory / (dmg + ".sparkle")).read_bytes()
        signature = check_item(xml, tag, build, dmg, assets[dmg].size, sidecar)
        command("scripts/deadline", "300", "--", "swift", "scripts/verify_sparkle.swift",
                str(directory / dmg), data=f"{key}\n{signature}\n".encode(), timeout=340)

    published = command("curl", "-q", "--fail", "--silent", "--proto", "=https", "--location",
                        "--max-redirs", "0", "--max-time", "30", "--max-filesize", "1048576", FEED_URL)
    if published != xml or snapshot(tag, commit) != release:
        raise VerificationError("Stale appcast or changed release")
    hosted.require_remote_refs(refs)
    checkout()
    hosted.report(f"Published pre-release {identifier} tag {tag} commit {commit} build {build}")
    for name, asset in sorted(assets.items()):
        hosted.report(f"Asset {asset.identifier} {name} length {asset.size} sha256 {asset.digest}")
    hosted.report("verify-release.sh passed IPA exclusion, checksums, stapling, Gatekeeper, team, app ID, build and detach")
    hosted.report(f"Appcast {feed} Sparkle signature verified against the project key")


def main():
    try:
        inputs = request()
        checkout()
        verify(*inputs)
    except VerificationError as error:
        print(str(error), file=sys.stderr)
        return 1
    except subprocess.CalledProcessError as error:
        print(f"Release check child failed with exit {error.returncode}", file=sys.stderr)
        return error.returncode
    except subprocess.TimeoutExpired:
        print("Release check timed out", file=sys.stderr)
        return 124
    except (OSError, KeyError, TypeError, ValueError, ET.ParseError, plistlib.InvalidFileException):
        print("Release identity, asset or appcast verification failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
