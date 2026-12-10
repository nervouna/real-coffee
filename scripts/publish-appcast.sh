#!/usr/bin/env bash
set -euo pipefail

repo="nervouna/real-coffee"
scripts_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
deadline="${scripts_dir}/deadline"
verify_deadline_seconds=300
feed_name="appcast.xml"
feed_ref="refs/heads/appcast"
keep_items=10

usage() {
  printf 'usage: publish-appcast.sh <tag> [--dry-run]\n' >&2
  exit 2
}

fail() {
  printf 'FAIL %s\n' "$1" >&2
  exit 1
}

tag=""
dry_run=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      dry_run=1
      shift
      ;;
    -*) usage ;;
    *)
      [[ -z "${tag}" ]] || usage
      tag="$1"
      shift
      ;;
  esac
done
[[ -n "${tag}" ]] || usage
[[ "${tag}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || fail "tag ${tag} is not a plain tag name"

git_repo() {
  git -C "${scripts_dir}" "$@"
}

release_json="$(gh release view "${tag}" --repo "${repo}" --json assets,publishedAt)" \
  || fail "release ${tag} cannot be read"
release_fields="$(python3 -c '
import json, sys
data = json.loads(sys.argv[1])
names = [asset["name"] for asset in data["assets"]]
dmgs = [name for name in names if name.endswith(".dmg")]
print(data["publishedAt"])
print(len(dmgs))
print(dmgs[0] if len(dmgs) == 1 else "")
print("yes" if len(dmgs) == 1 and dmgs[0] + ".sparkle" in names else "no")
' "${release_json}")" || fail "release ${tag} cannot be read"
published_at="$(sed -n 1p <<<"${release_fields}")"
dmg_count="$(sed -n 2p <<<"${release_fields}")"
dmg_name="$(sed -n 3p <<<"${release_fields}")"
has_sparkle="$(sed -n 4p <<<"${release_fields}")"
[[ "${dmg_count}" == 1 ]] || fail "expected exactly one DMG asset, found ${dmg_count}"
[[ "${dmg_name}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || fail "asset name ${dmg_name} is not a plain file name"
[[ "${has_sparkle}" == yes ]] || fail "missing asset ${dmg_name}.sparkle"

verify_out="$("${scripts_dir}/verify-release.sh" "${tag}")" || fail "verify-release.sh ${tag}"
printf '%s\n' "${verify_out}"
verified_digest="$(sed -n "s/^ok   checksum ${dmg_name//./\\.} \([0-9a-f]\{64\}\)$/\1/p" <<<"${verify_out}")"
[[ "${verified_digest}" =~ ^[0-9a-f]{64}$ ]] || fail "verify-release.sh did not report the digest of ${dmg_name}"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/publish-appcast.XXXXXX")"
mount_dir="${work_dir}/mount"
attached=""
cleanup() {
  local status=$?
  if [[ -n "${attached}" ]]; then
    hdiutil detach "${mount_dir}" -quiet >/dev/null 2>&1 \
      || hdiutil detach "${mount_dir}" -force -quiet >/dev/null 2>&1 \
      || { printf 'FAIL detach %s\n' "${mount_dir}" >&2; exit 1; }
  fi
  rm -rf "${work_dir}"
  exit "${status}"
}
trap cleanup EXIT

mkdir "${work_dir}/assets"
gh release download "${tag}" --repo "${repo}" --dir "${work_dir}/assets" \
  --pattern "${dmg_name}" --pattern "${dmg_name}.sparkle" \
  || fail "download of release ${tag} failed"
dmg="${work_dir}/assets/${dmg_name}"
sparkle="${dmg}.sparkle"
[[ -f "${dmg}" ]] || fail "missing asset ${dmg_name}"
[[ -f "${sparkle}" ]] || fail "missing asset ${dmg_name}.sparkle"

actual_digest="$(python3 -c '
import hashlib, sys
digest = hashlib.sha256()
with open(sys.argv[1], "rb") as handle:
    for chunk in iter(lambda: handle.read(1 << 20), b""):
        digest.update(chunk)
print(digest.hexdigest())
' "${dmg}")" || fail "digest of ${dmg_name}"
[[ "${actual_digest}" == "${verified_digest}" ]] || fail "${dmg_name} differs from the DMG verify-release.sh checked"
printf 'ok   digest %s\n' "${dmg_name}"

[[ "$(wc -l <"${sparkle}" | tr -d ' ')" == 1 ]] || fail "${dmg_name}.sparkle is not one line"
sparkle_line="$(cat "${sparkle}")"
sparkle_pattern='^sparkle:edSignature="([A-Za-z0-9+/]+={0,2})" length="([0-9]+)"$'
[[ "${sparkle_line}" =~ ${sparkle_pattern} ]] || fail "${dmg_name}.sparkle is malformed"
signature="${BASH_REMATCH[1]}"
length="${BASH_REMATCH[2]}"
dmg_size="$(wc -c <"${dmg}" | tr -d ' ')"
[[ "${length}" == "${dmg_size}" ]] || fail "length ${length} in ${dmg_name}.sparkle is not the size ${dmg_size} of ${dmg_name}"

mkdir "${mount_dir}"
attached=1
hdiutil attach -nobrowse -readonly -mountpoint "${mount_dir}" "${dmg}" >/dev/null 2>&1 || fail "mount ${dmg_name}"
app="${mount_dir}/RealCoffee.app"
[[ -d "${app}" && ! -L "${app}" ]] || fail "RealCoffee.app missing from ${dmg_name}"
app_fields="$(python3 -c '
import base64, plistlib, sys
info = plistlib.load(open(sys.argv[1], "rb"))
build = info["CFBundleVersion"]
short = info["CFBundleShortVersionString"]
key = info["SUPublicEDKey"]
assert isinstance(build, str) and build.isascii() and build.isdigit()
assert isinstance(short, str) and short.isascii() and short.strip() != "" and short.isprintable()
assert isinstance(key, str) and len(base64.b64decode(key, validate=True)) == 32
print(build)
print(short)
print(key)
' "${app}/Contents/Info.plist" 2>/dev/null)" || fail "build number, short version and SUPublicEDKey of RealCoffee.app cannot be read"
hdiutil detach "${mount_dir}" -quiet >/dev/null 2>&1 \
  || hdiutil detach "${mount_dir}" -force -quiet >/dev/null 2>&1 \
  || fail "detach ${dmg_name}"
attached=""
build="$(sed -n 1p <<<"${app_fields}")"
short_version="$(sed -n 2p <<<"${app_fields}")"
public_key="$(sed -n 3p <<<"${app_fields}")"
printf 'ok   build %s version %s\n' "${build}" "${short_version}"

cat >"${work_dir}/verify.swift" <<'SWIFT'
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let keyData = Data(base64Encoded: arguments[1]),
      let signature = Data(base64Encoded: arguments[2]),
      let message = FileManager.default.contents(atPath: arguments[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      key.isValidSignature(signature, for: message)
else {
    exit(1)
}
SWIFT
"${deadline}" "${verify_deadline_seconds}" -- \
  swift "${work_dir}/verify.swift" "${public_key}" "${signature}" "${dmg}" >/dev/null 2>&1 </dev/null \
  || fail "Sparkle signature of ${dmg_name} does not verify against the SUPublicEDKey of its app"
printf 'ok   Sparkle signature %s\n' "${dmg_name}"

parent=""
old_feed=""
set +e
remote_line="$(git_repo ls-remote --exit-code origin "${feed_ref}")"
ls_status=$?
set -e
case "${ls_status}" in
  0)
    parent="$(cut -f1 <<<"${remote_line}")"
    [[ "${parent}" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || fail "appcast branch cannot be read"
    git_repo fetch --quiet --no-tags origin "${feed_ref}" || fail "appcast branch cannot be fetched"
    [[ "$(git_repo rev-parse --verify --quiet FETCH_HEAD)" == "${parent}" ]] || fail "appcast branch moved while it was read"
    old_feed="${work_dir}/old-${feed_name}"
    git_repo cat-file blob "${parent}:${feed_name}" >"${old_feed}" || fail "${feed_name} cannot be read from the appcast branch"
    ;;
  2) ;;
  *) fail "appcast branch cannot be read" ;;
esac

new_feed="${work_dir}/${feed_name}"
python3 - "${old_feed}" "${new_feed}" "${tag}" "${build}" "${short_version}" "${published_at}" \
  "https://github.com/${repo}/releases/download/${tag}/${dmg_name}" "${length}" "${signature}" "${keep_items}" <<'PY'
import datetime
import email.utils
import sys
import xml.etree.ElementTree as ET

old, out, tag, build, short_version, published, url, length, signature, keep = sys.argv[1:]
sparkle = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", sparkle)


def name(local):
    return f"{{{sparkle}}}{local}"


if old:
    try:
        root = ET.parse(old).getroot()
    except ET.ParseError as error:
        raise SystemExit(f"FAIL existing feed is malformed: {error}")
    channel = root.find("channel")
    if root.tag != "rss" or channel is None:
        raise SystemExit("FAIL existing feed has no rss channel")
else:
    root = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(root, "channel")
    ET.SubElement(channel, "title").text = "Real Coffee"

items = channel.findall("item")
versions = []
for item in items:
    version = (item.findtext(name("version")) or "").strip()
    if not (version.isascii() and version.isdigit()):
        raise SystemExit("FAIL existing feed has an item without a numeric sparkle:version")
    versions.append(int(version))
if versions and int(build) <= max(versions):
    raise SystemExit(f"FAIL build {build} is not above the newest item's build {max(versions)}")

published_time = datetime.datetime.fromisoformat(published.replace("Z", "+00:00"))
if published_time.tzinfo is None:
    raise SystemExit("FAIL release publish time has no time zone")

item = ET.Element("item")
ET.SubElement(item, "title").text = tag
ET.SubElement(item, "pubDate").text = email.utils.format_datetime(
    published_time.astimezone(datetime.timezone.utc), usegmt=True
)
ET.SubElement(item, name("version")).text = build
ET.SubElement(item, name("shortVersionString")).text = short_version
ET.SubElement(item, name("channel")).text = "prerelease"
ET.SubElement(item, name("minimumSystemVersion")).text = "14.0"
ET.SubElement(
    item,
    "enclosure",
    {
        "url": url,
        "length": length,
        "type": "application/octet-stream",
        name("edSignature"): signature,
    },
)

position = list(channel).index(items[0]) if items else len(channel)
channel.insert(position, item)
for stale in channel.findall("item")[int(keep):]:
    channel.remove(stale)
ET.indent(root)
ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
with open(out, "a", encoding="utf-8") as handle:
    handle.write("\n")
PY
printf 'ok   %s item %s build %s\n' "${feed_name}" "${tag}" "${build}"

if [[ -n "${dry_run}" ]]; then
  cat "${new_feed}"
  exit 0
fi

blob="$(git_repo hash-object -w "${new_feed}")" || fail "${feed_name} cannot be stored"
tree="$(printf '100644 blob %s\t%s\n' "${blob}" "${feed_name}" | git_repo mktree)" || fail "appcast tree cannot be made"
parent_args=()
[[ -z "${parent}" ]] || parent_args=(-p "${parent}")
commit="$(git_repo commit-tree "${tree}" "${parent_args[@]+"${parent_args[@]}"}" -m "appcast: ${tag}")" \
  || fail "appcast commit cannot be made"
git_repo push --quiet origin "${commit}:${feed_ref}" || fail "push to the appcast branch was rejected"
printf 'ok   pushed %s to appcast\n' "${commit}"
