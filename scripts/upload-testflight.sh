#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

archive_only=false
team_id="${DEVELOPMENT_TEAM:-T7976FL2LP}"
keys_dir="${HOME}/.local/share/apple-keys"
key_id="${RC_ASC_KEY_ID:-6N5CZ492QP}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --archive-only)
            archive_only=true
            shift
            ;;
        *)
            printf 'usage: %s [--archive-only]\n' "$0" >&2
            exit 1
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'error: scripts/upload-testflight.sh requires macOS (Darwin)\n' >&2
    exit 1
fi

auth_args=()
if [[ "${archive_only}" == false ]]; then
    key_path="${keys_dir}/AuthKey_${key_id}.p8"
    issuer_path="${keys_dir}/Issuer_ID"
    if [[ ! -f "${key_path}" ]]; then
        printf 'error: API key for RC_ASC_KEY_ID=%s not found at %s\n' "${key_id}" "${key_path}" >&2
        exit 1
    fi
    if [[ ! -s "${issuer_path}" ]]; then
        printf 'error: issuer ID file missing or empty at %s\n' "${issuer_path}" >&2
        exit 1
    fi
    issuer_id="$(tr -d '[:space:]' < "${issuer_path}")"
    auth_args=(
        -authenticationKeyPath "${key_path}"
        -authenticationKeyID "${key_id}"
        -authenticationKeyIssuerID "${issuer_id}"
    )
fi

for tool in xcodegen xcodebuild codesign; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        printf 'error: required tool not found: %s\n' "${tool}" >&2
        exit 1
    fi
done

if [[ ! -x /usr/libexec/PlistBuddy ]]; then
    printf 'error: /usr/libexec/PlistBuddy not found\n' >&2
    exit 1
fi

work_dir="build/testflight"
derived_data="build/DerivedData/testflight"
archive_path="${work_dir}/RealCoffeeiOS.xcarchive"
export_dir="${work_dir}/export"
export_options_plist="${work_dir}/ExportOptions.plist"

rm -rf "${work_dir}"
mkdir -p "${work_dir}"

./scripts/build-apple-rust.sh --ios --release
xcodegen generate --spec apple/project.yml

build_number="$(git rev-list --count HEAD)"

xcodebuild archive \
    -project apple/RealCoffee.xcodeproj \
    -scheme RealCoffeeiOS \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "${archive_path}" \
    -derivedDataPath "${derived_data}" \
    DEVELOPMENT_TEAM="${team_id}" \
    CODE_SIGN_STYLE=Automatic \
    CURRENT_PROJECT_VERSION="${build_number}" \
    -allowProvisioningUpdates \
    ${auth_args[@]+"${auth_args[@]}"}

app_path="${archive_path}/Products/Applications/RealCoffeeiOS.app"
appex_path="${app_path}/PlugIns/RealCoffeeiOSAutoFill.appex"

verify_bundle() {
    local target="$1"
    local label="$2"
    local expected_id="$3"
    local bundle_id entitlements
    if [[ ! -d "${target}" ]]; then
        printf 'error: %s missing at %s\n' "${label}" "${target}" >&2
        exit 1
    fi
    bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${target}/Info.plist" 2>/dev/null || true)"
    if [[ "${bundle_id}" != "${expected_id}" ]]; then
        printf 'error: %s bundle identifier must be %s (got %s)\n' "${label}" "${expected_id}" "${bundle_id}" >&2
        exit 1
    fi
    codesign --verify --deep --strict "${target}"
    entitlements="$(codesign -d --entitlements - --xml "${target}" 2>/dev/null || true)"
    if ! grep -Fq '<string>group.io.damao.realcoffee</string>' <<<"${entitlements}"; then
        printf 'error: %s missing app group entitlement\n' "${label}" >&2
        exit 1
    fi
    if ! grep -Fq "<string>${team_id}.io.damao.realcoffee.shared</string>" <<<"${entitlements}"; then
        printf 'error: %s missing keychain access group entitlement\n' "${label}" >&2
        exit 1
    fi
    printf '%s: %s, app group group.io.damao.realcoffee, keychain group %s.io.damao.realcoffee.shared\n' "${label}" "${bundle_id}" "${team_id}"
}

verify_bundle "${app_path}" "RealCoffeeiOS.app" "io.damao.realcoffee.ios"
verify_bundle "${appex_path}" "RealCoffeeiOSAutoFill.appex" "io.damao.realcoffee.ios.autofill"

encryption="$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "${app_path}/Info.plist" 2>/dev/null || true)"
if [[ "${encryption}" != "false" ]]; then
    printf 'error: RealCoffeeiOS.app Info.plist must set ITSAppUsesNonExemptEncryption to NO (got %s)\n' "${encryption}" >&2
    exit 1
fi
printf 'RealCoffeeiOS.app: ITSAppUsesNonExemptEncryption false\n'

if [[ "${archive_only}" == true ]]; then
    printf 'Archived %s\n' "${archive_path}"
    exit 0
fi

cat > "${export_options_plist}" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key>
	<string>app-store-connect</string>
	<key>destination</key>
	<string>upload</string>
	<key>signingStyle</key>
	<string>automatic</string>
	<key>teamID</key>
	<string>${team_id}</string>
</dict>
</plist>
PLIST

xcodebuild -exportArchive \
    -archivePath "${archive_path}" \
    -exportPath "${export_dir}" \
    -exportOptionsPlist "${export_options_plist}" \
    -allowProvisioningUpdates \
    "${auth_args[@]}"

printf 'Uploaded build %s to App Store Connect\n' "${build_number}"
