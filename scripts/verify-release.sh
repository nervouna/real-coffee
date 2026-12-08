#!/usr/bin/env bash
set -euo pipefail

repo="nervouna/real-coffee"

usage() {
  printf 'usage: verify-release.sh <tag> [--deliver <ssh-host>]\n' >&2
  exit 2
}

fail() {
  printf 'FAIL %s\n' "$1" >&2
  exit 1
}

tag=""
host=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --deliver)
      [[ $# -ge 2 ]] || usage
      host="$2"
      shift 2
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
if [[ -n "${host}" ]]; then
  [[ "${host}" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]] || fail "ssh host ${host} is not a plain host alias"
fi

assets="$(gh release view "${tag}" --repo "${repo}" --json assets --jq '.assets[].name')" \
  || fail "release ${tag} cannot be read"
if grep -qi '\.ipa$' <<<"${assets}"; then
  fail "release ${tag} has an IPA asset"
fi
printf 'ok   no IPA asset\n'

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/verify-release.XXXXXX")"
trap 'rm -rf "${work_dir}"' EXIT

gh release download "${tag}" --repo "${repo}" --dir "${work_dir}" \
  --pattern '*.dmg' --pattern '*.zip' --pattern '*.sha256' \
  || fail "download of release ${tag} failed"

shopt -s nullglob
dmgs=("${work_dir}"/*.dmg)
zips=("${work_dir}"/*.zip)
shopt -u nullglob
[[ ${#dmgs[@]} -eq 1 ]] || fail "expected exactly one DMG asset, found ${#dmgs[@]}"
[[ ${#zips[@]} -eq 1 ]] || fail "expected exactly one zip asset, found ${#zips[@]}"
dmg="${dmgs[0]}"
zip="${zips[0]}"
dmg_name="$(basename "${dmg}")"
zip_name="$(basename "${zip}")"
for name in "${dmg_name}" "${zip_name}"; do
  [[ "${name}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || fail "asset name ${name} is not a plain file name"
done
files=("${dmg_name}" "${dmg_name}.sha256" "${zip_name}" "${zip_name}.sha256")
for name in "${files[@]}"; do
  [[ -s "${work_dir}/${name}" ]] || fail "missing asset ${name}"
done
printf 'ok   downloaded %s\n' "${files[*]}"

expected=()
for name in "${dmg_name}" "${zip_name}"; do
  read -r recorded _ <"${work_dir}/${name}.sha256" || true
  [[ "${recorded:-}" =~ ^[0-9A-Fa-f]{64}$ ]] || fail "sidecar of ${name} does not hold a SHA-256 digest"
  recorded="$(tr 'A-F' 'a-f' <<<"${recorded}")"
  actual="$(shasum -a 256 "${work_dir}/${name}" | cut -d' ' -f1)"
  [[ "${actual}" == "${recorded}" ]] || fail "checksum of ${name}"
  expected+=("${recorded}")
  printf 'ok   checksum %s\n' "${name}"
done

xcrun stapler validate "${dmg}" >/dev/null 2>&1 || fail "stapler validate ${dmg_name}"
printf 'ok   stapler validate %s\n' "${dmg_name}"

spctl -a -t open --context context:primary-signature "${dmg}" >/dev/null 2>&1 \
  || fail "spctl assessment of ${dmg_name}"
printf 'ok   spctl accepted %s\n' "${dmg_name}"

[[ -n "${host}" ]] || exit 0

remote_dir="Downloads/RealCoffee-${tag}"
local_paths=()
for name in "${files[@]}"; do
  local_paths+=("${work_dir}/${name}")
done

ssh -o BatchMode=yes "${host}" "mkdir -p ~/${remote_dir}" || fail "cannot create ${remote_dir} on ${host}"
scp -o BatchMode=yes "${local_paths[@]}" "${host}:${remote_dir}/" || fail "copy to ${host} failed"
printf 'ok   copied to %s:~/%s\n' "${host}" "${remote_dir}"

remote_out="$(ssh -o BatchMode=yes "${host}" \
  "cd ~/${remote_dir} && shasum -a 256 '${dmg_name}' '${zip_name}'" 2>/dev/null)" \
  || fail "remote checksum on ${host}"
remote_names=("${dmg_name}" "${zip_name}")
[[ "$(wc -l <<<"${remote_out}" | tr -d ' ')" -eq 2 ]] || fail "remote checksum on ${host}"
for i in 0 1; do
  read -r remote_digest remote_name <<<"$(sed -n "$((i + 1))p" <<<"${remote_out}")"
  remote_name="${remote_name#\*}"
  [[ "${remote_name}" == "${remote_names[i]}" && "${remote_digest}" == "${expected[i]}" ]] \
    || fail "remote checksum on ${host}"
done
printf 'ok   remote checksums on %s\n' "${host}"
