#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

export LC_ALL=C
export ANDROID_NDK_HOME="${ANDROID_HOME:?}/ndk/27.2.12479018"
export ANDROID_NDK_ROOT="$ANDROID_NDK_HOME"
export NDK_HOME="$ANDROID_NDK_HOME"
export CARGO_BUILD_JOBS=2
export CARGO_PROFILE_DEV_DEBUG=0
unset CARGO_NDK_OUTPUT_PATH

grep -Fx 'Pkg.Revision = 27.2.12479018' "$ANDROID_NDK_HOME/source.properties"
cargo ndk --version | grep -Fx 'cargo-ndk 4.1.2'
rustc --version
cargo --version
cargo tree --locked -p uniffi --depth 0
toolchains=("$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)
[[ "${#toolchains[@]}" == 1 ]]
"${toolchains[0]}/clang" --version

mkdir -p android/build
work="$(mktemp -d "$PWD/android/build/ffi-work.XXXXXXXX")"
trap 'rm -rf -- "$work"' EXIT
export CARGO_TARGET_DIR="$work/target"

./scripts/deadline 900 -- cargo build --locked -p rc-ffi --bin uniffi-bindgen
./scripts/deadline 1800 -- cargo ndk --platform 26 --target arm64-v8a --target x86_64 \
    rustc --locked --release -p rc-ffi --lib --no-default-features --crate-type cdylib -- \
    -C link-arg=-Wl,-soname,librc_ffi.so \
    -C link-arg=-Wl,-z,max-page-size=16384 \
    -C link-arg=-Wl,-z,common-page-size=16384

generate() {
    local abi="$1"
    local target="$2"
    local library="$work/jniLibs/$abi/librc_ffi.so"
    mkdir -p "$work/jniLibs/$abi"
    cp "$CARGO_TARGET_DIR/$target/release/librc_ffi.so" "$library"
    ./scripts/deadline 120 -- "$CARGO_TARGET_DIR/debug/uniffi-bindgen" generate \
        --language kotlin --config "$PWD/android/uniffi.toml" --no-format \
        --out-dir "$work/$abi" "$library"
}

generate arm64-v8a aarch64-linux-android
generate x86_64 x86_64-linux-android
python3 android/verify_ffi.py "$work" "${toolchains[0]}/llvm-readelf"
out="$(mktemp -d "$PWD/android/build/ffi.XXXXXXXX")"
mv "$work/arm64-v8a" "$out/kotlin"
mv "$work/jniLibs" "$out/jniLibs"
printf 'Android bindings ready in %s\n' "$out"
