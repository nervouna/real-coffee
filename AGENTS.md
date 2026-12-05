# Real Coffee

Cross-platform Vaultwarden client (shared Rust core + native macOS, Chrome MV3, iOS, Android shells).

Developed with the `orchestrate` skill (`/Users/damao/.agents/skills/orchestrate/SKILL.md`).

## Standing Grants (Private Repo Only)

While `nervouna/real-coffee` is private, the orchestrator has standing permission to:
- create and edit milestones, issues, labels, and comments
- push branches
- dispatch implementers without pre-approving individual specs
- squash-merge accepted PRs (`orch.py merge --method squash`)
- tag and publish pre-releases

Making the repository public requires explicit user approval.

## Repository Layout

- `crates/`: shared Rust workspace (`rc-core`, bindings, native messaging host, CLI smoke tools)
- `apple/`: native macOS and iOS apps + AutoFill extensions (SwiftUI / AppKit)
- `extension/`: Chrome MV3 extension (TypeScript + WASM / Native Messaging)
- `android/`: native Android app + AutoFill service (Kotlin / Jetpack Compose)
- `scripts/`: repo lint/check entrypoint (`./scripts/check`) and local Vaultwarden container harness

Load subtree `AGENTS.md` files only when modifying that subtree.

## Non-Negotiable Rules

1. **Zero comments in hand-written source code**: enforced by `./scripts/check` across `.rs`, `.swift`, `.ts`, `.tsx`, `.js`, `.mjs`, `.kt`, `.kts`, `.py`, `.sh`, `.css`. Only line-1 shebangs (`#!/...`) in executable scripts, line-1 `// swift-tools-version:` toolchain directives in `Package.swift`, and tool-generated binding directories are exempt. Configure linters in config files, never inline suppression comments.
2. **Executable checks over prose**: enforce invariants with types, linters, and tests. Do not add human-facing docs or READMEs duplicating what code and checks express.
3. **Vaultwarden protocol fidelity**: preserve unknown Vaultwarden JSON fields losslessly on round-trip; never mutate server contracts; never weaken crypto or skip tests.
4. **No secret leaks**: never log plaintext passwords, keys, tokens, or vault entries; never commit credentials.
5. **Git conventions**: branch from `origin/main` as `<N>-<slug>`, Conventional Commits in English, no attribution or co-author lines, never rebase or force-push.
6. **Canonical identifiers**: canonical bundle/package ID is `io.damao.realcoffee` (App Group `group.io.damao.realcoffee` on iOS, `$(TeamIdentifierPrefix)io.damao.realcoffee` on macOS, Keychain suffix `io.damao.realcoffee.shared`, Native Messaging host `io.damao.realcoffee`, Android `applicationId` `io.damao.realcoffee`).
7. **Post-merge cleanup**: after merging a PR, remove merged worktrees and orphaned Xcode `DerivedData` directories via `./scripts/cleanup-worktrees.sh` (inspect with `--dry-run` first when unsure).

## Entrypoints

- Full local gate (format, lint, zero-comment, tests): `./scripts/check`
- Apple Rust FFI & XCFramework build (macOS + iOS): `./scripts/build-apple-rust.sh --all`
- Local Vaultwarden E2E harness (Apple `container` CLI): `./scripts/vw-test.sh`
- Live Vaultwarden E2E suite (`rc-core` + extension WASM): `./scripts/test-e2e.sh`
- Extension WASM build: `./scripts/build-extension-wasm.sh`
- Extension check (typecheck, bundle, unit tests): `npm --prefix extension run check`
- Extension zip pre-release package: `./scripts/package-extension.sh`
- Worktree & orphaned Xcode DerivedData cleanup: `./scripts/cleanup-worktrees.sh` (`--dry-run` to preview)
- Orchestrate gate check (no Codex Cloud on this repo): `orch.py gates --pr <N> --no-codex`
- Human Verification & Action Queue (pinned): `#24`

## Host Environment

- macOS arm64 (`Xcode 27.1`, `iOS 27.0` simulator), `rustc 1.98.1` (`aarch64-apple-darwin`, `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `wasm32-unknown-unknown`, `x86_64-apple-ios`), `node v24.23.0` (CI runs `ubuntu-latest` with newer stable Rust e.g. `1.100.0`, including `clippy::assert_is_empty`)
- Apple `container` CLI v1.7.1 (`container-apiserver` running)
- `gh` authenticated as `nervouna` (SSH)
- Paid Apple Developer account with Developer ID cert and notarization credentials on host
- Android JDK and NDK not yet installed (deferred until M5)
