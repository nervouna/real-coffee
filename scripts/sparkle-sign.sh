#!/usr/bin/env bash
set -uo pipefail

if [[ $# -ne 3 ]]; then
    printf 'usage: %s <dmg> <sign_update> <sha256>\n' "$0" >&2
    exit 2
fi

dmg_path="$1"
sign_update="$2"
expected_digest="$3"
sparkle_path="${dmg_path}.sparkle"
deadline="$(dirname "${BASH_SOURCE[0]}")/deadline"
deadline_seconds="${SPARKLE_SIGN_DEADLINE_SECONDS:-120}"

rm -f "${sparkle_path}"

none() {
    printf 'Sparkle signature: none (%s)\n' "$1"
    exit 0
}

[[ -f "${dmg_path}" ]] || none "DMG not found"
[[ -x "${sign_update}" ]] || none "sign_update not found"

actual_digest="$(shasum -a 256 "${sign_update}" 2>/dev/null | cut -d' ' -f1)"
[[ -n "${actual_digest}" && "${actual_digest}" == "${expected_digest}" ]] || none "sign_update digest mismatch"

if [[ -n "${SPARKLE_ED_KEY_FILE:-}" ]]; then
    key_args=(--ed-key-file "${SPARKLE_ED_KEY_FILE}")
else
    key_args=(--account io.damao.realcoffee)
fi

out_file="$(mktemp)"
trap 'rm -f "${out_file}"' EXIT

"${deadline}" "${deadline_seconds}" -- "${sign_update}" "${dmg_path}" "${key_args[@]}" >"${out_file}" 2>/dev/null </dev/null
status=$?
if [[ ${status} -ne 0 ]]; then
    none "sign_update failed with status ${status}"
fi

line="$(cat "${out_file}")"
if [[ ! "${line}" =~ ^sparkle:edSignature=\"[^\"]+\"\ length=\"[0-9]+\"$ ]]; then
    none "unexpected sign_update output"
fi

printf '%s\n' "${line}" > "${sparkle_path}"
printf 'Sparkle signature: %s\n' "${sparkle_path}"
