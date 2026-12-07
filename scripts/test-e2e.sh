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

cleanup() {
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

reset_json="$(./scripts/vw-test.sh reset)"
vw_url="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["url"])' "${reset_json}")"
export RC_VW_URL="${vw_url}"

if [[ "${run_core}" == true ]]; then
  cargo test -p rc-core --test vaultwarden_e2e -- --ignored --nocapture
fi

if [[ "${run_extension}" == true ]]; then
  ./scripts/build-extension-wasm.sh
  node --test extension/tests/e2e/vaultwarden_wasm_e2e.ts
fi

if [[ "${run_interop}" == true ]]; then
  npm ci --prefix scripts/interop --ignore-scripts --no-audit --no-fund
  rm -rf "${interop_scratch}"
  mkdir -p "${interop_scratch}"
  RC_INTEROP_BW="$(pwd -P)/scripts/interop/bw.sh" RC_INTEROP_SCRATCH="${interop_scratch}" \
    cargo test -p rc-core --test interop_e2e -- --ignored --nocapture --test-threads=1
fi
