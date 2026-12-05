#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

target_macos=false
target_ios=false
profile="debug"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --macos)
            target_macos=true
            shift
            ;;
        --ios)
            target_ios=true
            shift
            ;;
        --all)
            target_macos=true
            target_ios=true
            shift
            ;;
        --release)
            profile="release"
            shift
            ;;
        *)
            printf 'usage: %s [--macos] [--ios] [--all] [--release]\n' "$0" >&2
            exit 1
            ;;
    esac
done

if [[ "${target_macos}" == false && "${target_ios}" == false ]]; then
    target_macos=true
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    printf 'error: scripts/build-apple-rust.sh requires macOS (Darwin)\n' >&2
    exit 1
fi

cargo_build_target() {
    local rust_target="$1"
    local deploy_var="$2"
    local deploy_val="$3"
    if [[ "${profile}" == "release" ]]; then
        env "${deploy_var}=${deploy_val}" cargo build -p rc-ffi --lib --no-default-features --target "${rust_target}" --release
    else
        env "${deploy_var}=${deploy_val}" cargo build -p rc-ffi --lib --no-default-features --target "${rust_target}"
    fi
}

macos_deployment_target="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
ios_deployment_target="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
cargo_target_dir="${CARGO_TARGET_DIR:-target}"

ffi_gen_dir="apple/Packages/RealCoffeeKit/Sources/RealCoffeeFFI/generated"
swift_gen_dir="apple/Packages/RealCoffeeKit/Sources/RealCoffeeKit/generated"
headers_dir="apple/.rust-artifacts/headers"
xcframework_path="apple/.rust-artifacts/RealCoffeeFFI.xcframework"

mkdir -p "${ffi_gen_dir}" "${swift_gen_dir}" "${headers_dir}"

lib_for_bindgen=""
xcframework_args=()

if [[ "${target_macos}" == true ]]; then
    macos_target="aarch64-apple-darwin"
    cargo_build_target "${macos_target}" "MACOSX_DEPLOYMENT_TARGET" "${macos_deployment_target}"
    macos_lib_src="${cargo_target_dir}/${macos_target}/${profile}/librc_ffi.a"
    macos_artifact_dir="apple/.rust-artifacts/macos"
    mkdir -p "${macos_artifact_dir}"
    cp "${macos_lib_src}" "${macos_artifact_dir}/librc_ffi.a"
    lib_for_bindgen="${macos_lib_src}"
    xcframework_args+=(-library "${macos_artifact_dir}/librc_ffi.a" -headers "${headers_dir}")
fi

if [[ "${target_ios}" == true ]]; then
    ios_device_target="aarch64-apple-ios"
    ios_sim_arm_target="aarch64-apple-ios-sim"
    ios_sim_x64_target="x86_64-apple-ios"

    cargo_build_target "${ios_device_target}" "IPHONEOS_DEPLOYMENT_TARGET" "${ios_deployment_target}"
    cargo_build_target "${ios_sim_arm_target}" "IPHONEOS_DEPLOYMENT_TARGET" "${ios_deployment_target}"
    cargo_build_target "${ios_sim_x64_target}" "IPHONEOS_DEPLOYMENT_TARGET" "${ios_deployment_target}"

    ios_device_src="${cargo_target_dir}/${ios_device_target}/${profile}/librc_ffi.a"
    ios_sim_arm_src="${cargo_target_dir}/${ios_sim_arm_target}/${profile}/librc_ffi.a"
    ios_sim_x64_src="${cargo_target_dir}/${ios_sim_x64_target}/${profile}/librc_ffi.a"

    ios_device_dir="apple/.rust-artifacts/ios-device"
    ios_sim_dir="apple/.rust-artifacts/ios-simulator"
    mkdir -p "${ios_device_dir}" "${ios_sim_dir}"

    cp "${ios_device_src}" "${ios_device_dir}/librc_ffi.a"
    lipo -create "${ios_sim_arm_src}" "${ios_sim_x64_src}" -output "${ios_sim_dir}/librc_ffi.a"

    if [[ -z "${lib_for_bindgen}" ]]; then
        lib_for_bindgen="${ios_device_src}"
    fi
    xcframework_args+=(-library "${ios_device_dir}/librc_ffi.a" -headers "${headers_dir}")
    xcframework_args+=(-library "${ios_sim_dir}/librc_ffi.a" -headers "${headers_dir}")
fi

cargo run -p rc-ffi --bin uniffi-bindgen -- generate \
    --library "${lib_for_bindgen}" \
    --language swift \
    --out-dir "${ffi_gen_dir}"

mv "${ffi_gen_dir}/rc_ffi.swift" "${swift_gen_dir}/rc_ffi.swift"
if [[ -f "${ffi_gen_dir}/RealCoffeeFFI.modulemap" ]]; then
    mv "${ffi_gen_dir}/RealCoffeeFFI.modulemap" "${ffi_gen_dir}/module.modulemap"
fi

rm -rf "${headers_dir}"
mkdir -p "${headers_dir}"
cp "${ffi_gen_dir}/RealCoffeeFFI.h" "${headers_dir}/RealCoffeeFFI.h"
cp "${ffi_gen_dir}/module.modulemap" "${headers_dir}/module.modulemap"

rm -rf "${xcframework_path}"
xcodebuild -create-xcframework "${xcframework_args[@]}" -output "${xcframework_path}"
