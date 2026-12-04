#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

target_macos=false
profile="debug"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --macos)
            target_macos=true
            shift
            ;;
        --release)
            profile="release"
            shift
            ;;
        *)
            printf 'usage: %s [--macos] [--release]\n' "$0" >&2
            exit 1
            ;;
    esac
done

if [[ "${target_macos}" == false ]]; then
    target_macos=true
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'error: scripts/build-apple-rust.sh requires macOS (Darwin)\n' >&2
    exit 1
fi

rust_target="aarch64-apple-darwin"
macos_deployment_target="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

if [[ "${profile}" == "release" ]]; then
    MACOSX_DEPLOYMENT_TARGET="${macos_deployment_target}" cargo build -p rc-ffi --lib --no-default-features --target "${rust_target}" --release
else
    MACOSX_DEPLOYMENT_TARGET="${macos_deployment_target}" cargo build -p rc-ffi --lib --no-default-features --target "${rust_target}"
fi

lib_src="target/${rust_target}/${profile}/librc_ffi.a"
artifact_dir="apple/.rust-artifacts/macos"
ffi_gen_dir="apple/Packages/RealCoffeeKit/Sources/RealCoffeeFFI/generated"
swift_gen_dir="apple/Packages/RealCoffeeKit/Sources/RealCoffeeKit/generated"

mkdir -p "${artifact_dir}" "${ffi_gen_dir}" "${swift_gen_dir}"
cp "${lib_src}" "${artifact_dir}/librc_ffi.a"

cargo run -p rc-ffi --bin uniffi-bindgen -- generate \
    --library "${lib_src}" \
    --language swift \
    --out-dir "${ffi_gen_dir}"

mv "${ffi_gen_dir}/rc_ffi.swift" "${swift_gen_dir}/rc_ffi.swift"
if [[ -f "${ffi_gen_dir}/RealCoffeeFFI.modulemap" ]]; then
    mv "${ffi_gen_dir}/RealCoffeeFFI.modulemap" "${ffi_gen_dir}/module.modulemap"
fi
