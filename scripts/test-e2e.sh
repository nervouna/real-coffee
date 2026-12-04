#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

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

cargo test -p rc-core --test vaultwarden_e2e -- --ignored --nocapture
