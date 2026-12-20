#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

case "${RC_VW_BACKEND:-apple}" in
  docker) exec python3 "${SCRIPT_DIR}/vw_docker.py" "$@" ;;
  apple) ;;
  *) exit 2 ;;
esac

ROOT_DIGEST="$(printf '%s' "${REPO_ROOT}" | shasum -a 256)"
ROOT_DIGEST="${ROOT_DIGEST%% *}"

RC_VW_CONTAINER="${RC_VW_CONTAINER:-real-coffee-vw-${ROOT_DIGEST:0:8}}"
RC_VW_PORT="${RC_VW_PORT:-$((20000 + 16#${ROOT_DIGEST:8:8} % 10000))}"
RC_VW_IMAGE="${RC_VW_IMAGE:-vaultwarden/server:latest}"

DATA_DIR="${REPO_ROOT}/.local-test/vw-data-${RC_VW_CONTAINER}"
URL="http://127.0.0.1:${RC_VW_PORT}"

DEADLINE="${SCRIPT_DIR}/deadline"
VW_START_DEADLINE_SECONDS="${RC_VW_START_DEADLINE_SECONDS:-300}"
VW_ALIVE_DEADLINE_SECONDS="${RC_VW_ALIVE_DEADLINE_SECONDS:-60}"
VW_STOP_DEADLINE_SECONDS="${RC_VW_STOP_DEADLINE_SECONDS:-30}"

container_exists() {
  container ls --all -q | grep -Fxq "${RC_VW_CONTAINER}"
}

container_running() {
  container ls -q | grep -Fxq "${RC_VW_CONTAINER}"
}

is_alive() {
  local code
  code="$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "${URL}/alive" 2>/dev/null || true)"
  [[ "${code}" == "200" ]]
}

print_running_json() {
  printf '{"status":"running","url":"%s","container":"%s"}\n' "${URL}" "${RC_VW_CONTAINER}"
}

print_down_json() {
  printf '{"status":"stopped","container":"%s"}\n' "${RC_VW_CONTAINER}"
}

print_status_stopped_json() {
  printf '{"status":"stopped","url":"%s","container":"%s"}\n' "${URL}" "${RC_VW_CONTAINER}"
}

remove_container() {
  if container_running; then
    "${DEADLINE}" "${VW_STOP_DEADLINE_SECONDS}" -- container stop "${RC_VW_CONTAINER}" >/dev/null 2>&1 || true
  fi
  if container_exists; then
    "${DEADLINE}" "${VW_STOP_DEADLINE_SECONDS}" -- container delete --force "${RC_VW_CONTAINER}" >/dev/null 2>&1 || true
  fi
}

cmd_down() {
  remove_container
  rm -rf "${DATA_DIR}"
  print_down_json
}

cmd_up() {
  if container_running && is_alive; then
    print_running_json
    return 0
  fi

  remove_container
  rm -rf "${DATA_DIR}"
  mkdir -p "${DATA_DIR}"

  "${DEADLINE}" "${VW_START_DEADLINE_SECONDS}" -- container run \
    -d \
    --progress none \
    --name "${RC_VW_CONTAINER}" \
    -p "127.0.0.1:${RC_VW_PORT}:80" \
    -v "${DATA_DIR}:/data" \
    -e "SIGNUPS_ALLOWED=true" \
    -e "DOMAIN=${URL}" \
    -e "WEBSOCKET_ENABLED=true" \
    -e "ROCKET_PORT=80" \
    "${RC_VW_IMAGE}" >/dev/null

  local alive_status
  if "${DEADLINE}" "${VW_ALIVE_DEADLINE_SECONDS}" -- bash -c '
    url="$1"
    container_name="$2"
    until [[ "$(curl -sS --max-time 2 -o /dev/null -w "%{http_code}" "${url}/alive" 2>/dev/null)" == "200" ]]; do
      if ! container ls -q | grep -Fxq "${container_name}"; then
        exit 1
      fi
      sleep 1
    done
  ' bash "${URL}" "${RC_VW_CONTAINER}"; then
    print_running_json
    return 0
  else
    alive_status=$?
  fi

  container logs "${RC_VW_CONTAINER}" >&2 || true
  return "${alive_status}"
}

cmd_status() {
  if container_running; then
    print_running_json
  else
    print_status_stopped_json
  fi
}

subcommand="${1:-}"
case "${subcommand}" in
  up)
    cmd_up
    ;;
  down)
    cmd_down
    ;;
  status)
    cmd_status
    ;;
  reset)
    cmd_down >/dev/null
    cmd_up
    ;;
  *)
    printf 'usage: %s {up|down|status|reset}\n' "$0" >&2
    exit 2
    ;;
esac
