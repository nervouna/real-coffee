#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

cargo build -p rc-wasm --target wasm32-unknown-unknown --release

mkdir -p extension/wasm
cp target/wasm32-unknown-unknown/release/rc_wasm.wasm extension/wasm/rc_wasm.wasm
