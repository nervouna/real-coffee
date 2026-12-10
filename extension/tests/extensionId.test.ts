import assert from "node:assert/strict";
import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { resolveExtensionRoot } from "./testHelpers.ts";

const PINNED_EXTENSION_ID = "docnifcdoocmdlcjdkplndedljbedjfo";

function extensionIdFromKey(key: string): string {
  const der = Buffer.from(key, "base64");
  const digest = crypto.createHash("sha256").update(der).digest("hex").slice(0, 32);
  return [...digest].map((digit) => String.fromCharCode(97 + Number.parseInt(digit, 16))).join("");
}

function builtKey(): string {
  const manifest = JSON.parse(
    fs.readFileSync(path.join(resolveExtensionRoot(), "dist", "manifest.json"), "utf8"),
  ) as { key?: unknown };
  assert.equal(typeof manifest.key, "string", "dist/manifest.json has no key");
  return manifest.key as string;
}

test("built manifest key is an RSA-2048 public key in DER form", () => {
  const key = crypto.createPublicKey({
    key: Buffer.from(builtKey(), "base64"),
    format: "der",
    type: "spki",
  });
  assert.equal(key.asymmetricKeyType, "rsa");
  assert.equal(key.asymmetricKeyDetails?.modulusLength, 2048);
});

test("built manifest key yields the pinned extension ID", () => {
  assert.equal(extensionIdFromKey(builtKey()), PINNED_EXTENSION_ID);
});

test("changing one character of the key changes the extension ID", () => {
  const key = builtKey();
  const flipped = key[10] === "A" ? "B" : "A";
  const altered = key.slice(0, 10) + flipped + key.slice(11);
  assert.notEqual(extensionIdFromKey(altered), PINNED_EXTENSION_ID);
});
