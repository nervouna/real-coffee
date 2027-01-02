# Real Coffee

Cross-platform Vaultwarden client (shared Rust core + native macOS, Chrome MV3, iOS, Android shells).

Use [deliver](.agents/skills/deliver/SKILL.md) in Persistent mode for both interactive and scheduled development.

## How This Repo Moves

- Codex maintains this repository. On 2026-12-07 the owner handed over technical and product decisions, except those the roadmap (#168) reserves for them: their real vault and the builds installed on their devices, security semantics, accounts, signing and money, and store submissions.
- Resume from the roadmap (#168), delivery log (#170) and open PRs. The owner controls the schedule. Scheduled runs must pass the exclusive preflight in `scripts/driver.py`. The `paused` label on #170 stops unattended work. Record owner-only steps and the working default in #24. Continue independent work while checks or decisions are pending.
- In an interactive session the person typing is the owner, and what they say comes first.
- The repository is public: an unfixed security hole in a released build is described in issues, PRs and commits only as far as its fix needs, and a P0 or P1 hole goes to a draft security advisory.

## Standing Grants

`nervouna/real-coffee` is public (since 2026-12-06). The maintainer has standing permission to:
- create and edit milestones, issues, labels, and comments
- push branches and open PRs
- dispatch implementers without pre-approving individual specs. Use automatic approval review for native workers and `codex exec --approve-for-me` for CLI workers.
- squash-merge accepted PRs with `gh pr merge <N> --squash --match-head-commit <reviewed-sha>`
- tag and publish pre-releases; a release never attaches an ad hoc IPA, because its provisioning profiles list registered device UDIDs

## Repository Layout

- `crates/`: shared Rust workspace (`rc-core`, bindings, native messaging host, CLI smoke tools)
- `apple/`: native macOS and iOS apps + AutoFill extensions (SwiftUI / AppKit)
- `extension/`: Chrome MV3 extension (TypeScript + WASM / Native Messaging)
- `android/`: native Android app + AutoFill service (Kotlin / Jetpack Compose)
- `scripts/`: repo lint/check entrypoint (`./scripts/check`) and local Vaultwarden container harness

Load subtree `AGENTS.md` files only when modifying that subtree.

## Non-Negotiable Rules

1. **Zero comments, minimal docs**: code, tests, and lint are the single source of truth, because testable code stays correct while comments and docs go stale. `./scripts/check` rejects comments in `.rs`, `.swift`, `.ts`, `.tsx`, `.js`, `.mjs`, `.kt`, `.kts`, `.py`, `.sh`, `.css`; only line-1 shebangs (`#!/...`) in executable scripts, line-1 `// swift-tools-version:` toolchain directives in `Package.swift`, tool-generated binding directories, and vendored upstream skills under `.agents/skills/` are exempt. Configure linters in config files, never inline suppression comments. Enforce invariants with types, linters, and tests; do not add human-facing docs or READMEs duplicating what code and checks express.
2. **Vaultwarden protocol fidelity**: preserve unknown Vaultwarden JSON fields losslessly on round-trip; never mutate server contracts; never weaken crypto or skip tests.
3. **No secret leaks**: never log plaintext passwords, keys, tokens, or vault entries; never commit credentials.
4. **Git conventions**: branch from `origin/main` as `<N>-<slug>`, Conventional Commits in English, no attribution or co-author lines, never rebase or force-push.
5. **Canonical identifiers**: canonical bundle/package ID is `io.damao.realcoffee` (App Group `group.io.damao.realcoffee` on iOS, `$(TeamIdentifierPrefix)io.damao.realcoffee` on macOS, Keychain suffix `io.damao.realcoffee.shared`, Native Messaging host `io.damao.realcoffee`, Android `applicationId` `io.damao.realcoffee`). Unsigned macOS builds (`CODE_SIGNING_ALLOWED=NO`) use the root `io.damao.realcoffee.dev` for the bundle identifiers of the app, AutoFill extension, Native Messaging helper and test bundles (e.g. `io.damao.realcoffee.dev.autofill`), signed builds keep them canonical, and a signed build never trusts a `.dev` identity.
6. **Post-merge cleanup**: after merging a PR, remove merged worktrees and orphaned Xcode `DerivedData` directories via `./scripts/cleanup-worktrees.sh` (inspect with `--dry-run` first when unsure).

## Entrypoints

- For implementation, rework and independent review, use GitHub-hosted CI (check) and Apple (changes, macos and ios when selected). Treat local acceptance commands as coverage requirements. Push first, open a draft PR, then inspect `gh pr checks <PR>` and `gh run view <run> --json event,headSha,attempt,jobs,conclusion`. Compare the current PR head, base and merge refs with each job's tested commit and tree again at acceptance. Record job links, counts, skips and required cases. For main, compare the push commit and tree.
- Download the matching `ios-review-<run>-<attempt>` with `gh run download <run> -n <name> -D <empty-directory>`. Inspect only as data. Verify `summary.txt`, including the filter-bar interaction and layout results. Filter-bar screenshots are not required, including on earlier runs. Missing, stale, failed or timed-out evidence stays pending without local fallback. Conditional skips, live services, manual interactions and physical devices are separate.
- Intentional local reproduction (format, lint, zero-comment, tests): `"$HOME/.agents/skills/simq/bin/simq" run --device <iOS Simulator UDID> -- ./scripts/check` (the iOS tests use `$SIMQ_DEVICE`; parallel runs need distinct devices; Xcode builds go to `build/DerivedData/`)
- Apple Rust FFI & XCFramework build (macOS + iOS): `./scripts/build-apple-rust.sh --all`
- Local Vaultwarden E2E harness (Apple `container` CLI): `./scripts/vw-test.sh`
- Live Vaultwarden E2E suite (`rc-core` + extension WASM): `./scripts/test-e2e.sh`
- Extension WASM build: `./scripts/build-extension-wasm.sh`
- Extension check (typecheck, bundle, unit tests): `npm --prefix extension run check`
- Extension zip pre-release package: `./scripts/package-extension.sh`
- Worktree & orphaned Xcode DerivedData cleanup: `./scripts/cleanup-worktrees.sh` (`--dry-run` to preview)
- Require passing hosted checks, Codex Cloud review and explicit independent approval of the latest head under `deliver`. Fix or answer every P1/P2 with evidence. Request a Cloud re-review with `@codex review` after addressing findings. Recheck the integration against current main before merging and verify the resulting push separately.
- Owner queue (pinned): `#24`; roadmap: `#168`; delivery log: `#170`

## Host Environment

- macOS arm64 (`Xcode 27.1`, `iOS 27.0` simulator), `rustc 1.98.1` (`aarch64-apple-darwin`, `aarch64-apple-ios`, `aarch64-apple-ios-sim`, `wasm32-unknown-unknown`, `x86_64-apple-ios`), `node v24.23.0` (CI runs `ubuntu-latest` with newer stable Rust e.g. `1.100.0`, including `clippy::assert_is_empty`)
- Apple `container` CLI v1.7.1 (`container-apiserver` running)
- `gh` authenticated as `nervouna` (SSH)
- Paid Apple Developer account with Developer ID cert and notarization credentials on host
- Android toolchain and hosted verification: #14
