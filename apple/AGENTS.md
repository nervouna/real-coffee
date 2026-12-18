# Apple Subtree (`apple/`)

## Commands

Run from repo root:
- `./scripts/build-apple-rust.sh --all` (or `--macos` / `--ios`; append `--release` for release static libraries)
- `swift test --package-path apple/Packages/RealCoffeeKit`
- `xcodegen generate --spec apple/project.yml`
- `xcodebuild test -project apple/RealCoffee.xcodeproj -scheme RealCoffee -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO`
- `(cd apple/Packages/RealCoffeeKit && xcodebuild test -scheme RealCoffeeKit -destination "platform=iOS Simulator,id=<UDID>" CODE_SIGNING_ALLOWED=NO)`
- `xcodebuild test -project apple/RealCoffee.xcodeproj -scheme RealCoffeeiOS -destination "platform=iOS Simulator,id=<UDID>" CODE_SIGNING_ALLOWED=NO`

## Rules

- Zero comments in all hand-written `.swift` files (`scripts/lint_no_comments.py`), except line-1 `// swift-tools-version:` in `Package.swift`.
- Place all UniFFI-generated `.swift`, `.h`, and `module.modulemap` files under lowercase `generated/` directories (`Sources/RealCoffeeFFI/generated/` and `Sources/RealCoffeeKit/generated/`).
- Never commit generated UniFFI bindings, `.a` static libraries, `.xcframework`, `.build/`, or `.xcodeproj` artifacts (`apple/.rust-artifacts/` and `generated/` are gitignored).
- Keep secret material out of logs and errors; bridge secret operations into `rc-core` via `RealCoffeeKit` / `rc-ffi`.
- A toolbar group is all icon-only buttons or all text-only buttons, never a mix (lint cannot see inside composed menus and helper views, so this stays a review rule).
