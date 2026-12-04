# Rust Workspace (`crates/`)

## Commands

Run from repo root:
- `cargo fmt --all -- --check`
- `cargo clippy --workspace --all-targets -- -D warnings`
- `cargo test --workspace`

## Crate Boundaries

- `rc-core`: platform-independent domain, secret, crypto, sync, and storage logic. No `unsafe` code (`unsafe_code = "forbid"`), no `println!`, and no panicking unwraps in production code.
- `rc-cli`: thin CLI wrapper over `rc-core` for smoke testing and headless operations.

## Invariants

- Wrap secret strings and byte buffers in `SecretString` / `SecretBytes` (`zeroize::Zeroizing`). Both types emit `[REDACTED]` for `Debug` and `Display`, compare in constant time (`subtle::ConstantTimeEq`), and never implement `Serialize`.
- `CoreError` variants must carry diagnostic context only, never raw secret material.
- Zero comments in `.rs` files; configure lint overrides in `Cargo.toml` or `clippy.toml`.
