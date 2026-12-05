#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

run_core=true
run_extension=true

if [[ $# -gt 0 ]]; then
  run_core=false
  run_extension=false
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
      *)
        printf 'usage: %s [--core] [--extension]\n' "$0" >&2
        exit 2
        ;;
    esac
  done
fi

cleanup() {
  ./scripts/vw-test.sh down >/dev/null 2>&1 || true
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
