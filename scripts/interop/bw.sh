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

BITWARDENCLI_APPDATA_DIR="${appdata_dir}" exec node "${interop_dir}/node_modules/@bitwarden/cli/build/bw.js" "$@"
