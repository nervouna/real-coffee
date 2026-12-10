#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

for tool in cargo node npm python3 zip shasum; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    printf 'error: required tool not found: %s\n' "${tool}" >&2
    exit 1
  fi
done

./scripts/build-extension-wasm.sh
npm --prefix extension run check

dist_ext="extension/dist"
required_files=(
  "manifest.json"
  "wasm/rc_wasm.wasm"
  "background.js"
  "content.js"
  "popup.html"
  "popup.js"
  "popup.css"
  "offscreen.html"
  "offscreen.js"
  "icons/icon-16.png"
  "icons/icon-32.png"
  "icons/icon-48.png"
  "icons/icon-128.png"
)

for rel in "${required_files[@]}"; do
  target="${dist_ext}/${rel}"
  if [[ ! -s "${target}" ]]; then
    printf 'error: missing or empty extension artifact: %s\n' "${target}" >&2
    exit 1
  fi
done

version_and_id="$(python3 - "${dist_ext}" <<'PY'
import base64
import hashlib
import json
import pathlib
import re
import sys

dist_dir = pathlib.Path(sys.argv[1])
manifest_path = dist_dir / "manifest.json"
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))

if manifest.get("manifest_version") != 3:
    raise SystemExit("error: manifest_version must be 3")

version = manifest.get("version")
if not isinstance(version, str) or not re.fullmatch(r"\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?", version):
    raise SystemExit(f"error: invalid extension version in manifest.json: {version!r}")

key = manifest.get("key")
if not isinstance(key, str) or not key:
    raise SystemExit("error: manifest.json has no key; the extension ID would depend on the folder it is loaded from")
try:
    der = base64.b64decode(key, validate=True)
except ValueError:
    raise SystemExit("error: manifest key is not valid base64")
extension_id = "".join(chr(ord("a") + int(digit, 16)) for digit in hashlib.sha256(der).hexdigest()[:32])

csp = manifest.get("content_security_policy", {}).get("extension_pages", "")
if "'wasm-unsafe-eval'" not in csp:
    raise SystemExit("error: manifest CSP missing 'wasm-unsafe-eval'")

wasm_magic = (dist_dir / "wasm" / "rc_wasm.wasm").read_bytes()[:4]
if wasm_magic != b"\x00asm":
    raise SystemExit("error: rc_wasm.wasm has invalid WebAssembly magic header")

forbidden_suffixes = {".map", ".env", ".pem", ".key", ".p12", ".pfx", ".sqlite", ".db", ".log"}
secret_patterns = [
    re.compile(r"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----"),
    re.compile(r"\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b"),
    re.compile(r"\b(?:sk-ant-[A-Za-z0-9_-]{16,}|sk-proj-[A-Za-z0-9_-]{16,}|sk_live_[A-Za-z0-9]{16,})\b"),
    re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{10,}\b"),
]

for path in sorted(dist_dir.rglob("*")):
    if path.is_dir():
        continue
    name = path.name
    if name.startswith(".") or path.suffix.lower() in forbidden_suffixes:
        raise SystemExit(f"error: forbidden artifact in extension/dist: {path}")
    if path.suffix.lower() in {".json", ".js", ".html", ".css"}:
        content = path.read_text(encoding="utf-8")
        for pattern in secret_patterns:
            if pattern.search(content):
                raise SystemExit(f"error: potential secret material detected in {path}")

print(version, extension_id)
PY
)"
version="${version_and_id% *}"
extension_id="${version_and_id#* }"

mkdir -p dist
zip_name="real-coffee-extension-${version}.zip"
zip_path="dist/${zip_name}"
sha_path="${zip_path}.sha256"

rm -f "${zip_path}" "${sha_path}"
(cd "${dist_ext}" && zip -r -X -q "../../${zip_path}" .)
(cd dist && shasum -a 256 "${zip_name}" > "${zip_name}.sha256")
(cd dist && shasum -a 256 -c "${zip_name}.sha256")

python3 - "${zip_path}" "${required_files[@]}" <<'PY'
import sys
import zipfile

zip_path = sys.argv[1]
required = set(sys.argv[2:])
with zipfile.ZipFile(zip_path, "r") as zf:
    names = set(zf.namelist())
    missing = sorted(required - names)
    if missing:
        raise SystemExit(f"error: zip missing expected entries: {missing}")
    bad = [n for n in names if n.startswith("__MACOSX") or n.endswith(".DS_Store")]
    if bad:
        raise SystemExit(f"error: zip contains forbidden metadata entries: {bad}")
PY

printf 'Packaged %s\n' "${zip_path}"
printf 'Extension ID %s\n' "${extension_id}"
printf 'Checksum %s\n' "${sha_path}"
