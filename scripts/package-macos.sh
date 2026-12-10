#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

skip_notarize=false
notary_profile="${NOTARY_PROFILE:-real-coffee}"
signing_identity="${SIGNING_IDENTITY:-Developer ID Application: Guan Xiaoyu (T7976FL2LP)}"
team_id="${DEVELOPMENT_TEAM:-T7976FL2LP}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-notarize)
            skip_notarize=true
            shift
            ;;
        --notary-profile)
            if [[ $# -lt 2 || -z "$2" ]]; then
                printf 'error: --notary-profile requires a non-empty argument\n' >&2
                exit 1
            fi
            notary_profile="$2"
            shift 2
            ;;
        *)
            printf 'usage: %s [--skip-notarize] [--notary-profile <name>]\n' "$0" >&2
            exit 1
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'error: scripts/package-macos.sh requires macOS (Darwin)\n' >&2
    exit 1
fi

required_tools=(xcodegen xcodebuild codesign hdiutil shasum ditto python3)
if [[ "${skip_notarize}" == false ]]; then
    required_tools+=(xcrun spctl)
fi

for tool in "${required_tools[@]}"; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        printf 'error: required tool not found: %s\n' "${tool}" >&2
        exit 1
    fi
done

if [[ ! -x /usr/libexec/PlistBuddy ]]; then
    printf 'error: /usr/libexec/PlistBuddy not found\n' >&2
    exit 1
fi

work_dir="build/macos-package"
archive_path="${work_dir}/RealCoffee.xcarchive"
export_dir="${work_dir}/export"
export_options_plist="${work_dir}/ExportOptions.plist"
dmg_stage_dir="${work_dir}/dmg-stage"
packages_dir="${work_dir}/SourcePackages"
sparkle_sign_update_sha256="43c249771bafc3aa581228abae00731a012d324691b8292860896635050be76b"

cleanup() {
    rm -rf "${work_dir}"
}
trap cleanup EXIT

rm -rf "${work_dir}"
mkdir -p "${work_dir}" "${dmg_stage_dir}" dist
rm -f dist/*.sparkle

./scripts/build-apple-rust.sh --macos --release
rm -f dist/real-coffee-extension-*.zip
./scripts/package-extension.sh
extension_zip=(dist/real-coffee-extension-*.zip)
xcodegen generate --spec apple/project.yml

build_number="$(git rev-list --count HEAD)"

xcodebuild archive \
    -project apple/RealCoffee.xcodeproj \
    -scheme RealCoffee \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -archivePath "${archive_path}" \
    -clonedSourcePackagesDirPath "${packages_dir}" \
    ARCHS=arm64 \
    DEVELOPMENT_TEAM="${team_id}" \
    CODE_SIGN_STYLE=Automatic \
    CURRENT_PROJECT_VERSION="${build_number}" \
    -allowProvisioningUpdates

cat > "${export_options_plist}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>developer-id</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>${team_id}</string>
</dict>
</plist>
EOF

xcodebuild -exportArchive \
    -archivePath "${archive_path}" \
    -exportPath "${export_dir}" \
    -exportOptionsPlist "${export_options_plist}" \
    -allowProvisioningUpdates

app_path="${export_dir}/RealCoffee.app"
appex_path="${app_path}/Contents/PlugIns/RealCoffeeAutoFill.appex"
host_app_path="${app_path}/Contents/Helpers/RealCoffeeNativeMessagingHost.app"
host_path="${host_app_path}/Contents/MacOS/RealCoffeeNativeMessagingHost"
host_plist_path="${host_app_path}/Contents/Info.plist"
host_profile_path="${host_app_path}/Contents/embedded.provisionprofile"

if [[ ! -d "${app_path}" ]]; then
    printf 'error: exported app bundle missing at %s\n' "${app_path}" >&2
    exit 1
fi

if [[ ! -d "${appex_path}" ]]; then
    printf 'error: embedded AutoFill extension missing at %s\n' "${appex_path}" >&2
    exit 1
fi

python3 scripts/bundle_versions.py "${app_path}" "${build_number}"
python3 scripts/bundle_extension.py verify "${app_path}/Contents/Resources/ChromeExtension" "${extension_zip[0]}"

if [[ ! -d "${host_app_path}" ]]; then
    printf 'error: embedded Native Messaging helper app bundle missing at %s\n' "${host_app_path}" >&2
    exit 1
fi

if [[ ! -f "${host_path}" || ! -x "${host_path}" ]]; then
    printf 'error: embedded Native Messaging host binary missing at %s\n' "${host_path}" >&2
    exit 1
fi

if [[ ! -f "${host_profile_path}" ]]; then
    printf 'error: Native Messaging helper provisioning profile missing at %s\n' "${host_profile_path}" >&2
    exit 1
fi

host_package_type="$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "${host_plist_path}" 2>/dev/null || true)"
if [[ "${host_package_type}" != "APPL" ]]; then
    printf 'error: Native Messaging helper CFBundlePackageType must be APPL (got %s)\n' "${host_package_type}" >&2
    exit 1
fi

host_lsuielement="$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "${host_plist_path}" 2>/dev/null || true)"
if [[ "${host_lsuielement}" != "true" && "${host_lsuielement}" != "1" ]]; then
    printf 'error: Native Messaging helper LSUIElement must be true (got %s)\n' "${host_lsuielement}" >&2
    exit 1
fi

resign_bundle() {
    local target="$1"
    local ent_plist="$2"
    codesign -d --entitlements "${ent_plist}" --xml "${target}" >/dev/null 2>&1
    codesign --force --options runtime --timestamp --sign "${signing_identity}" --entitlements "${ent_plist}" "${target}"
}

render_host_entitlements() {
    local output_plist="$1"
    sed -e "s/\$(AppIdentifierPrefix)/${team_id}./g" -e "s/\$(TeamIdentifierPrefix)/${team_id}./g" "apple/RealCoffeeNativeMessagingHost/RealCoffeeNativeMessagingHost.entitlements" > "${output_plist}"
}

verify_target_entitlements() {
    local target="$1"
    local label="$2"
    local entitlements
    entitlements="$(codesign -d --entitlements - --xml "${target}" 2>/dev/null || true)"
    if ! printf '%s\n' "${entitlements}" | grep -Fq "<string>${team_id}.io.damao.realcoffee</string>"; then
        printf 'error: %s missing app group entitlement\n' "${label}" >&2
        exit 1
    fi
    if ! printf '%s\n' "${entitlements}" | grep -Fq "<string>${team_id}.io.damao.realcoffee.shared</string>"; then
        printf 'error: %s missing keychain access group entitlement\n' "${label}" >&2
        exit 1
    fi
}

current_sig_info="$(codesign -dvvv "${app_path}" 2>&1 || true)"
host_sig_info="$(codesign -dvvv "${host_app_path}" 2>&1 || true)"
if ! printf '%s\n' "${current_sig_info}" | grep -Fq "Authority=${signing_identity}" || ! printf '%s\n' "${host_sig_info}" | grep -Fq "Authority=${signing_identity}"; then
    resign_bundle "${appex_path}" "${work_dir}/appex.entitlements"
    if ! codesign -d --entitlements "${work_dir}/host.entitlements" --xml "${host_app_path}" >/dev/null 2>&1; then
        render_host_entitlements "${work_dir}/host.entitlements"
    fi
    codesign --force --options runtime --timestamp --sign "${signing_identity}" --entitlements "${work_dir}/host.entitlements" "${host_app_path}"
    resign_bundle "${app_path}" "${work_dir}/app.entitlements"
fi

codesign --verify --deep --strict --verbose=2 "${host_app_path}"
codesign --verify --deep --strict --verbose=2 "${appex_path}"
codesign --verify --deep --strict --verbose=2 "${app_path}"

verify_target_entitlements "${host_app_path}" "Native Messaging host"
verify_target_entitlements "${appex_path}" "AutoFill extension"
verify_target_entitlements "${app_path}" "RealCoffee.app"

python3 - "${host_path}" <<'PY'
import json
import struct
import subprocess
import sys

host_path = sys.argv[1]
payload = json.dumps({"id": "pkg-smoke", "method": "ping"}).encode("utf-8")
frame = struct.pack("<I", len(payload)) + payload

proc = subprocess.run(
    [host_path],
    input=frame,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    timeout=15,
    check=False,
)

if proc.returncode == 0:
    sys.stderr.write("error: Native Messaging host served an unverified caller\n")
    sys.exit(1)

expected = b'{"ok":false,"error":"callerRejected"}'
expected_frame = struct.pack("<I", len(expected)) + expected
if proc.stdout != expected_frame:
    sys.stderr.write(f"error: expected exactly one callerRejected frame, got {proc.stdout!r}\n")
    sys.exit(1)

print("Native Messaging caller rejection smoke check: ok")
PY

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${app_path}/Contents/Info.plist")"
dmg_name="RealCoffee-${version}-macos-arm64.dmg"
dmg_path="dist/${dmg_name}"
sha_path="${dmg_path}.sha256"

rm -f "${dmg_path}" "${sha_path}"
ditto "${app_path}" "${dmg_stage_dir}/RealCoffee.app"
ln -s /Applications "${dmg_stage_dir}/Applications"

hdiutil create \
    -volname "Real Coffee" \
    -srcfolder "${dmg_stage_dir}" \
    -ov \
    -format UDZO \
    "${dmg_path}"

codesign --force --sign "${signing_identity}" --timestamp "${dmg_path}"
codesign --verify --deep --strict --verbose=2 "${dmg_path}"

if [[ "${skip_notarize}" == false ]]; then
    xcrun notarytool submit "${dmg_path}" --keychain-profile "${notary_profile}" --wait
    xcrun stapler staple "${dmg_path}"
    spctl --assess --type open --context context:primary-signature -v "${dmg_path}"
fi

(cd dist && shasum -a 256 "${dmg_name}" > "${dmg_name}.sha256")

./scripts/sparkle-sign.sh "${dmg_path}" "${packages_dir}/artifacts/sparkle/Sparkle/bin/sign_update" "${sparkle_sign_update_sha256}"

printf 'Packaged %s\n' "${dmg_path}"
printf 'Checksum %s\n' "${sha_path}"
