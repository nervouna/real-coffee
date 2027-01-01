#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
repo_root="$(pwd)"

DEADLINE="${repo_root}/scripts/deadline"
PROXY_READY_DEADLINE_SECONDS="${RC_PROXY_READY_DEADLINE_SECONDS:-15}"
CORE_E2E_DEADLINE_SECONDS="${RC_CORE_E2E_DEADLINE_SECONDS:-1800}"
EXTENSION_E2E_DEADLINE_SECONDS="${RC_EXTENSION_E2E_DEADLINE_SECONDS:-900}"
INTEROP_E2E_DEADLINE_SECONDS="${RC_INTEROP_E2E_DEADLINE_SECONDS:-1800}"
PROXY_RUN_DEADLINE_SECONDS="${RC_PROXY_RUN_DEADLINE_SECONDS:-$((INTEROP_E2E_DEADLINE_SECONDS + PROXY_READY_DEADLINE_SECONDS + 60))}"
NPM_CI_DEADLINE_SECONDS="${RC_NPM_CI_DEADLINE_SECONDS:-300}"
APPLE_BUILD_DEADLINE_SECONDS="${RC_APPLE_BUILD_DEADLINE_SECONDS:-1800}"
APPLE_E2E_DEADLINE_SECONDS="${RC_APPLE_E2E_DEADLINE_SECONDS:-1800}"

run_core=true
run_extension=true
run_interop=true
run_apple=false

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
      --apple)
        run_apple=true
        shift
        ;;
      *)
        printf 'usage: %s [--core] [--extension] [--interop] [--apple]\n' "$0" >&2
        exit 2
        ;;
    esac
  done
fi

interop_scratch="$(pwd -P)/.local-test/interop"
hosted=false
if [[ "${RC_VW_BACKEND:-}" == docker ]]; then
  hosted=true
  umask 077
  [[ "${RC_VW_JOB:-}" =~ ^[0-9a-f]{32}$ && "${RC_VW_INSTANCE:-}" =~ ^[0-9a-f]{32}$ ]] || exit 2
  job_dir="$(pwd -P)/.local-test/${RC_VW_JOB}"
  [[ ! -L .local-test && ! -L "${job_dir}" ]] || exit 2
  interop_scratch="${job_dir}/${RC_VW_INSTANCE}"
  mkdir "${interop_scratch}"
fi
interop_tls="${interop_scratch}/tls"
proxy_port="${RC_INTEROP_PROXY_PORT:-18443}"
proxy_pid=""

stop_proxy() {
  if [[ -n "${proxy_pid}" ]]; then
    local proxy_status=0
    local requested=true
    kill "${proxy_pid}" >/dev/null 2>&1 || requested=false
    wait "${proxy_pid}" >/dev/null 2>&1 || proxy_status=$?
    proxy_pid=""
    if [[ "${hosted}" == true && ( "${proxy_status}" != 143 || "${requested}" == false ) ]]; then
      if [[ "${proxy_status}" == 0 ]]; then
        return 1
      fi
      return "${proxy_status}"
    fi
  fi
}

start_proxy() {
  mkdir -p "${interop_tls}"
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=127.0.0.1" -addext "subjectAltName=IP:127.0.0.1" \
    -keyout "${interop_tls}/key.pem" -out "${interop_tls}/cert.pem" >/dev/null 2>&1
  "${DEADLINE}" "${PROXY_RUN_DEADLINE_SECONDS}" -- node scripts/interop/tls-proxy.mjs \
    "${interop_tls}/cert.pem" "${interop_tls}/key.pem" "${vw_url}" "${proxy_port}" &
  proxy_pid=$!
  local proxy_url="https://127.0.0.1:${proxy_port}"
  local proxy_status
  if "${DEADLINE}" "${PROXY_READY_DEADLINE_SECONDS}" -- bash -c '
    proxy_url="$1"
    cert="$2"
    pid="$3"
    until [[ "$(curl -sS --max-time 2 --cacert "${cert}" -o /dev/null -w "%{http_code}" "${proxy_url}/alive" 2>/dev/null)" == "200" ]]; do
      if ! kill -0 "${pid}" 2>/dev/null; then
        exit 1
      fi
      sleep 0.2
    done
  ' bash "${proxy_url}" "${interop_tls}/cert.pem" "${proxy_pid}"; then
    export RC_INTEROP_CLI_URL="${proxy_url}"
    export RC_INTEROP_CA_CERT="${interop_tls}/cert.pem"
    return 0
  else
    proxy_status=$?
  fi
  printf 'test-e2e.sh: the TLS proxy did not answer at %s\n' "${proxy_url}" >&2
  return "${proxy_status}"
}

cleanup() {
  local status=$?
  local cleanup_status=0
  trap - EXIT
  trap '' INT TERM HUP
  stop_proxy || cleanup_status=$?
  ./scripts/vw-test.sh down >/dev/null 2>&1 || cleanup_status=$?
  rm -rf "${interop_scratch}" || cleanup_status=$?
  if [[ "${status}" == 0 && "${hosted}" == true ]]; then
    status="${cleanup_status}"
  fi
  exit "${status}"
}

reset_harness() {
  local reset_json
  reset_json="$(./scripts/vw-test.sh reset)"
  vw_url="$(python3 -c 'import json, sys; print(json.loads(sys.argv[1])["url"])' "${reset_json}")"
  export RC_VW_URL="${vw_url}"
}

if [[ "${RC_VW_BACKEND:-}" == apple-live ]]; then
  [[ "${run_apple}" == true && "${run_core}" == false && "${run_extension}" == false && "${run_interop}" == false ]] || exit 2
  umask 077
  vw_url="$(python3 scripts/apple_live.py endpoint)"
  export RC_VW_URL="${vw_url}"
  apple_live_deadline() {
    python3 scripts/apple_live.py stage "$@"
  }
  DEADLINE=apple_live_deadline
else
  trap cleanup EXIT
  trap 'exit 130' INT TERM HUP
  reset_harness
fi

if [[ "${run_core}" == true ]]; then
  "${DEADLINE}" "${CORE_E2E_DEADLINE_SECONDS}" -- cargo test -p rc-core --test vaultwarden_e2e -- --ignored --nocapture
fi

if [[ "${run_extension}" == true ]]; then
  isolated_wasm=false
  if [[ "${hosted}" == true && "${run_core}" == true ]]; then
    isolated_wasm=true
    printf 'WASM stage: reset\n'
    reset_harness
    printf 'WASM stage: build\n'
  fi
  ./scripts/build-extension-wasm.sh
  node_args=(--test)
  if [[ "${hosted}" == true ]]; then
    node_args+=(--test-reporter=tap)
  fi
  if [[ "${isolated_wasm}" == true ]]; then
    printf 'WASM stage: live\n'
  fi
  "${DEADLINE}" "${EXTENSION_E2E_DEADLINE_SECONDS}" -- node "${node_args[@]}" extension/tests/e2e/vaultwarden_wasm_e2e.ts
  if [[ "${isolated_wasm}" == true ]]; then
    printf 'WASM stage: complete\n'
  fi
fi

if [[ "${run_core}" == true ]]; then
  reset_harness
  "${DEADLINE}" "${CORE_E2E_DEADLINE_SECONDS}" -- cargo test -p rc-core --test trash_e2e -- --ignored --nocapture
fi

if [[ "${run_interop}" == true ]]; then
  if [[ "${run_core}" == true || "${run_extension}" == true ]]; then
    reset_harness
  fi
  "${DEADLINE}" "${NPM_CI_DEADLINE_SECONDS}" -- npm ci --prefix scripts/interop --ignore-scripts --no-audit --no-fund
  if [[ "${hosted}" == false ]]; then
    rm -rf "${interop_scratch}"
    mkdir -p "${interop_scratch}"
  fi
  start_proxy
  RC_INTEROP_BW="$(pwd -P)/scripts/interop/bw.sh" RC_INTEROP_SCRATCH="${interop_scratch}" \
    "${DEADLINE}" "${INTEROP_E2E_DEADLINE_SECONDS}" -- cargo test -p rc-core --test interop_e2e -- --ignored --nocapture --test-threads=1
  if [[ "${hosted}" == true ]]; then
    profiles=("${interop_scratch}"/*/bw/data.json)
    [[ "${#profiles[@]}" -eq 3 ]]
    for profile in "${profiles[@]}"; do
      [[ -s "${profile}" && ! -L "${profile}" ]]
    done
    printf 'Verified three isolated CLI profiles\n'
  fi
fi

if [[ "${run_apple}" == true ]]; then
  if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'test-e2e.sh: --apple needs macOS\n' >&2
    exit 1
  fi
  if [[ "${run_core}" == true || "${run_extension}" == true || "${run_interop}" == true ]]; then
    reset_harness
  fi
  "${DEADLINE}" "${APPLE_BUILD_DEADLINE_SECONDS}" -- ./scripts/build-apple-rust.sh --macos
  RC_APPLE_E2E_EMAIL="apple-e2e-$(openssl rand -hex 8)@example.com"
  RC_APPLE_E2E_WRITE_EMAIL="apple-e2e-write-$(openssl rand -hex 8)@example.com"
  RC_APPLE_E2E_PASSWORD="$(openssl rand -base64 24)"
  export RC_APPLE_E2E_EMAIL RC_APPLE_E2E_WRITE_EMAIL RC_APPLE_E2E_PASSWORD
  "${DEADLINE}" "${APPLE_E2E_DEADLINE_SECONDS}" -- cargo test -p rc-core --test apple_seed_e2e -- --ignored --nocapture
  apple_tests=(--package-path apple/Packages/RealCoffeeKit --filter VaultStoreLive)
  if [[ "${RC_VW_BACKEND:-}" == apple-live ]]; then
    apple_tests+=(--no-parallel --jobs 2 --scratch-path "${TMPDIR}/swift")
  fi
  "${DEADLINE}" "${APPLE_E2E_DEADLINE_SECONDS}" -- swift test "${apple_tests[@]}"
fi
