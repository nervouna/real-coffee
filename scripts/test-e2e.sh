#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

run_core=true
run_extension=true
run_interop=true

if [[ $# -gt 0 ]]; then
  run_core=false
  run_extension=false
  run_interop=false
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --core)
        run_core=true
        shift
        ;;
      --extension)
        run_extension=true
        shift
        ;;
      --interop)
        run_interop=true
        shift
        ;;
      *)
        printf 'usage: %s [--core] [--extension] [--interop]\n' "$0" >&2
        exit 2
        ;;
    esac
  done
fi

interop_scratch="$(pwd -P)/.local-test/interop"
interop_tls="${interop_scratch}/tls"
proxy_port="${RC_INTEROP_PROXY_PORT:-18443}"
proxy_pid=""

stop_proxy() {
  if [[ -n "${proxy_pid}" ]]; then
    kill "${proxy_pid}" >/dev/null 2>&1 || true
    wait "${proxy_pid}" >/dev/null 2>&1 || true
    proxy_pid=""
  fi
}

start_proxy() {
  mkdir -p "${interop_tls}"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
    -keyout "${interop_tls}/key.pem" -out "${interop_tls}/cert.pem" >/dev/null 2>&1
  node scripts/interop/tls-proxy.mjs "${interop_tls}/cert.pem" "${interop_tls}/key.pem" \
    "${vw_url}" "${proxy_port}" &
  proxy_pid=$!
  local proxy_url="https://127.0.0.1:${proxy_port}"
  local attempt
  for attempt in $(seq 1 50); do
    if curl -sS --max-time 2 --cacert "${interop_tls}/cert.pem" -o /dev/null "${proxy_url}/alive" 2>/dev/null; then
      export RC_INTEROP_CLI_URL="${proxy_url}"
      export RC_INTEROP_CA_CERT="${interop_tls}/cert.pem"
      return 0
    fi
    if ! kill -0 "${proxy_pid}" 2>/dev/null; then
      break
    fi
    sleep 0.2
  done
  printf 'test-e2e.sh: the TLS proxy did not answer at %s (attempts: %s)\n' "${proxy_url}" "${attempt}" >&2
  return 1
}

cleanup() {
  stop_proxy
  ./scripts/vw-test.sh down >/dev/null 2>&1 || true
  rm -rf "${interop_scratch}"
}

on_signal() {
  trap - EXIT INT TERM
  cleanup
  exit 130
}

trap cleanup EXIT
trap on_signal INT TERM

reset_harness() {
  local reset_json
  reset_json="$(./scripts/vw-test.sh reset)"
  vw_url="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["url"])' "${reset_json}")"
  export RC_VW_URL="${vw_url}"
}

reset_harness

if [[ "${run_core}" == true ]]; then
  cargo test -p rc-core --test vaultwarden_e2e -- --ignored --nocapture
fi

if [[ "${run_extension}" == true ]]; then
  ./scripts/build-extension-wasm.sh
  node --test extension/tests/e2e/vaultwarden_wasm_e2e.ts
fi

if [[ "${run_interop}" == true ]]; then
  if [[ "${run_core}" == true || "${run_extension}" == true ]]; then
    reset_harness
  fi
  npm ci --prefix scripts/interop --ignore-scripts --no-audit --no-fund
  rm -rf "${interop_scratch}"
  mkdir -p "${interop_scratch}"
  start_proxy
  RC_INTEROP_BW="$(pwd -P)/scripts/interop/bw.sh" RC_INTEROP_SCRATCH="${interop_scratch}" \
    cargo test -p rc-core --test interop_e2e -- --ignored --nocapture --test-threads=1
fi
