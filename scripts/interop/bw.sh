#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  printf 'usage: %s <appdata-dir> <bw arguments>...\n' "$0" >&2
  exit 2
fi

interop_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
scratch_root="$(cd "${interop_dir}/../.." && pwd -P)/.local-test"
appdata_dir="$(cd "$1" && pwd -P)"
shift

if [[ "${appdata_dir}" != "${scratch_root}"/* ]]; then
  printf 'bw.sh: the CLI data directory must be under %s\n' "${scratch_root}" >&2
  exit 2
fi

ca_cert="${RC_INTEROP_CA_CERT:?bw.sh: RC_INTEROP_CA_CERT must name the TLS proxy certificate}"
ca_cert="$(cd "$(dirname "${ca_cert}")" && pwd -P)/$(basename "${ca_cert}")"
if [[ "${ca_cert}" != "${scratch_root}"/* || ! -f "${ca_cert}" ]]; then
  printf 'bw.sh: the TLS proxy certificate must be a file under %s\n' "${scratch_root}" >&2
  exit 2
fi

NODE_EXTRA_CA_CERTS="${ca_cert}" BITWARDENCLI_APPDATA_DIR="${appdata_dir}" \
  exec node "${interop_dir}/node_modules/@bitwarden/cli/build/bw.js" "$@"
