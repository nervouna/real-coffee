# Apple Subtree (`apple/`)

## Commands

Run from repo root:
- `./scripts/build-apple-rust.sh --macos` (append `--release` for release static library)
- `swift test --package-path apple/Packages/RealCoffeeKit`

## Rules

- Zero comments in all hand-written `.swift` files (`scripts/lint_no_comments.py`), except line-1 `// swift-tools-version:` in `Package.swift`.
- Place all UniFFI-generated `.swift`, `.h`, and `module.modulemap` files under lowercase `generated/` directories (`Sources/RealCoffeeFFI/generated/` and `Sources/RealCoffeeKit/generated/`).
- Never commit generated UniFFI bindings, `.a` static libraries, `.xcframework`, `.build/`, or `.xcodeproj` artifacts (`apple/.rust-artifacts/` and `generated/` are gitignored).
- Keep secret material out of logs and errors; bridge secret operations into `rc-core` via `RealCoffeeKit` / `rc-ffi`.
