# Rust Workspace (`crates/`)

## Commands

Run from repo root:
- `cargo fmt --all -- --check`
- `cargo clippy --workspace --all-targets -- -D warnings`
- `cargo test --workspace`
- `cargo test -p rc-core --no-default-features`
- `cargo check -p rc-core --no-default-features --target wasm32-unknown-unknown`
- `cargo clippy -p rc-wasm --target wasm32-unknown-unknown -- -D warnings`
- `./scripts/build-extension-wasm.sh`
- `node crates/rc-wasm/tests/wasm_smoke.mjs`

## Crate Boundaries

- `rc-core`: platform-independent domain, secret, crypto, sync, and storage logic (`native` feature gates `rusqlite`, `reqwest`, `storage`, `api::client`, `vault::engine`, `vault::now_utc_iso8601`, and `totp::generate_totp_now`). No `unsafe` code (`unsafe_code = "forbid"`), no `println!`, and no panicking unwraps in production code.
- `rc-wasm`: WebAssembly (`cdylib` + `rlib`) JSON-over-WASM dispatcher over `rc-core` (`default-features = false`). `unsafe` is isolated to `src/abi.rs` for linear-memory C-ABI helpers (`rc_wasm_alloc`, `rc_wasm_dealloc`, `rc_wasm_free_result`, `rc_wasm_invoke`) and `getrandom`'s custom WASM RNG hook (`__getrandom_v03_custom` -> `env::rc_wasm_get_random`).
- `rc-cli`: thin CLI wrapper over `rc-core` for smoke testing and headless operations.

## Invariants

- Wrap secret strings and byte buffers in `SecretString` / `SecretBytes` (`zeroize::Zeroizing`). Both types emit `[REDACTED]` for `Debug` and `Display`, compare in constant time (`subtle::ConstantTimeEq`), and never implement `Serialize`.
- `CoreError` variants must carry diagnostic context only, never raw secret material.
- Zero comments in `.rs` files; configure lint overrides in `Cargo.toml` or `clippy.toml`.
