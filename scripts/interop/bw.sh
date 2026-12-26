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

cli_url="${RC_INTEROP_CLI_URL:?bw.sh: RC_INTEROP_CLI_URL must name the TLS proxy URL}"
if [[ "${RC_VW_BACKEND:-}" == docker ]]; then
  [[ "${RC_VW_JOB:-}" =~ ^[0-9a-f]{32}$ && "${RC_VW_INSTANCE:-}" =~ ^[0-9a-f]{32}$ ]] || exit 2
  instance="${scratch_root}/${RC_VW_JOB}/${RC_VW_INSTANCE}"
  [[ "${RC_INTEROP_SCRATCH}" == "${instance}" && "${appdata_dir}" == "${instance}"/*/bw ]] || exit 2
  [[ "${ca_cert}" == "${instance}/tls/cert.pem" && ! -L "${ca_cert}" ]] || exit 2
  [[ "${RC_INTEROP_PROXY_PORT}" =~ ^[0-9]+$ && "${cli_url}" == "https://127.0.0.1:${RC_INTEROP_PROXY_PORT}" ]] || exit 2
  export NODE_TLS_REJECT_UNAUTHORIZED=1
fi
if [[ "${cli_url}" != https://127.0.0.1:* ]]; then
  printf 'bw.sh: RC_INTEROP_CLI_URL must be https://127.0.0.1:<port>\n' >&2
  exit 2
fi

if [[ $# -ge 2 && "$1" == "config" && "$2" == "server" ]]; then
  if [[ $# -ge 3 && "$3" != --* ]]; then
    printf 'bw.sh: the server URL comes from RC_INTEROP_CLI_URL\n' >&2
    exit 2
  fi
  set -- config server "${cli_url}" "${@:3}"
fi

NODE_EXTRA_CA_CERTS="${ca_cert}" BITWARDENCLI_APPDATA_DIR="${appdata_dir}" \
  exec node "${interop_dir}/node_modules/@bitwarden/cli/build/bw.js" "$@"
