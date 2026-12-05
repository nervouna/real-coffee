#!/usr/bin/env bash
set -euo pipefail

mode="install"
host_path=""
app_path=""
app_support_dir="${HOME}/Library/Application Support"
extension_id=""

usage() {
    printf 'usage: %s [--host-path <path>] [--app-path <RealCoffee.app>] [--app-support-dir <dir>] [--remove] <extension-id>\n' "$0" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --remove)
            mode="remove"
            shift
            ;;
        --host-path)
            if [[ $# -lt 2 || -z "$2" ]]; then
                printf 'error: --host-path requires a non-empty argument\n' >&2
                exit 1
            fi
            host_path="$2"
            shift 2
            ;;
        --app-path)
            if [[ $# -lt 2 || -z "$2" ]]; then
                printf 'error: --app-path requires a non-empty argument\n' >&2
                exit 1
            fi
            app_path="$2"
            shift 2
            ;;
        --app-support-dir)
            if [[ $# -lt 2 || -z "$2" ]]; then
                printf 'error: --app-support-dir requires a non-empty argument\n' >&2
                exit 1
            fi
            app_support_dir="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            usage
            exit 1
            ;;
        *)
            if [[ -n "${extension_id}" ]]; then
                usage
                exit 1
            fi
            extension_id="$1"
            shift
            ;;
    esac
done

browser_dirs=(
    "Google/Chrome/NativeMessagingHosts"
    "Chromium/NativeMessagingHosts"
    "BraveSoftware/Brave-Browser/NativeMessagingHosts"
    "Arc/User Data/NativeMessagingHosts"
    "Microsoft Edge/NativeMessagingHosts"
)

manifest_name="io.damao.realcoffee.json"

if [[ "${mode}" == "remove" ]]; then
    for rel_dir in "${browser_dirs[@]}"; do
        target_file="${app_support_dir}/${rel_dir}/${manifest_name}"
        if [[ -e "${target_file}" ]]; then
            rm -f "${target_file}"
            printf 'Removed %s\n' "${target_file}"
        fi
    done
    exit 0
fi

if [[ -z "${extension_id}" ]]; then
    usage
    exit 1
fi

if ! [[ "${extension_id}" =~ ^[a-p]{32}$ ]]; then
    printf 'error: extension ID must match ^[a-p]{32}$ (got %s)\n' "${extension_id}" >&2
    exit 1
fi

resolve_host_in_app() {
    local candidate_app="$1"
    local helper_app_bin="${candidate_app}/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
    local helpers_bin="${candidate_app}/Contents/Helpers/RealCoffeeNativeMessagingHost"
    local macos_bin="${candidate_app}/Contents/MacOS/RealCoffeeNativeMessagingHost"
    if [[ -f "${helper_app_bin}" && -x "${helper_app_bin}" ]]; then
        printf '%s\n' "${helper_app_bin}"
        return 0
    fi
    if [[ -f "${helpers_bin}" && -x "${helpers_bin}" ]]; then
        printf '%s\n' "${helpers_bin}"
        return 0
    fi
    if [[ -f "${macos_bin}" && -x "${macos_bin}" ]]; then
        printf '%s\n' "${macos_bin}"
        return 0
    fi
    return 1
}

if [[ -z "${host_path}" ]]; then
    if [[ -n "${app_path}" ]]; then
        host_path="$(resolve_host_in_app "${app_path}" || true)"
    else
        candidate_apps=(
            "/Applications/RealCoffee.app"
            "${HOME}/Applications/RealCoffee.app"
        )
        for candidate in "${candidate_apps[@]}"; do
            if host_path="$(resolve_host_in_app "${candidate}" || true)" && [[ -n "${host_path}" ]]; then
                break
            fi
        done
    fi
fi

if [[ -z "${host_path}" || ! -f "${host_path}" || ! -x "${host_path}" ]]; then
    printf 'error: RealCoffeeNativeMessagingHost executable not found; pass --host-path or --app-path\n' >&2
    exit 1
fi

manifest_json="$(python3 -c 'import json, sys; print(json.dumps({"name": "io.damao.realcoffee", "description": "Real Coffee Vaultwarden Native Messaging Host", "path": sys.argv[1], "type": "stdio", "allowed_origins": ["chrome-extension://" + sys.argv[2] + "/"]}, indent=2))' "${host_path}" "${extension_id}")"

for rel_dir in "${browser_dirs[@]}"; do
    target_dir="${app_support_dir}/${rel_dir}"
    target_file="${target_dir}/${manifest_name}"
    mkdir -p "${target_dir}"
    printf '%s\n' "${manifest_json}" > "${target_file}"
    printf 'Installed %s\n' "${target_file}"
done
