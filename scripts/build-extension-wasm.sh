#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

cargo_target_dir="${CARGO_TARGET_DIR:-target}"
cargo build -p rc-wasm --target wasm32-unknown-unknown --release

mkdir -p extension/wasm
cp "${cargo_target_dir}/wasm32-unknown-unknown/release/rc_wasm.wasm" extension/wasm/rc_wasm.wasm
