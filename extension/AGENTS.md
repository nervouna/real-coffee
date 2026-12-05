# Chrome MV3 Extension (`extension/`)

## Commands

Run from repo root:
- `./scripts/build-extension-wasm.sh`
- `npm --prefix extension ci`
- `npm --prefix extension run typecheck`
- `npm --prefix extension run build`
- `npm --prefix extension test`
- `npm --prefix extension run check`

## Rules

- Zero comments in all hand-written `.ts`, `.tsx`, `.js`, `.mjs`, and `.css` files (`scripts/lint_no_comments.py`). Avoid `//` inside regex literals.
- Keep `extension/manifest.json` `content_security_policy.extension_pages` set to `"script-src 'self' 'wasm-unsafe-eval'; object-src 'self'"`.
- Never log plaintext passwords, master keys, `UserKey`, OAuth tokens, or TOTP secrets via `console.*` or error strings.
- Store runtime unlock material only in `chrome.storage.session` restricted with `setAccessLevel({ accessLevel: "TRUSTED_CONTEXTS" })` (fail closed when it cannot be applied), never plaintext secrets in `chrome.storage.local` (the remember-device token is the sole exception, kept per account and cleared on sign-out), derive the token-encryption key with HKDF, and clear unlock material on lock or `chrome.alarms` idle timeout.
- Only extension-page messages and trusted user fill actions (`vault:getItem` with `userInitiated`) reset the idle timer; content-script status, list and settings calls never do.
- Commit `extension/package.json` and `extension/package-lock.json`; keep `extension/node_modules/`, `extension/dist/`, and `extension/wasm/` gitignored.
- Run tests natively on Node 24 (`node --test tests/*.test.ts`); keep TypeScript syntax erasable (`erasableSyntaxOnly`, `.ts` relative import extensions, explicit `import type`).
