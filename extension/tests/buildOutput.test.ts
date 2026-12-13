import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { resolveExtensionRoot } from "./testHelpers.ts";

function resourcePatternMatches(pattern: string, resource: string): boolean {
  const source = pattern
    .replace(/^\/+/, "")
    .split("*")
    .map((part) => part.replace(/[.+?^${}()|[\]\\]/g, "\\$&"))
    .join(".*");
  return new RegExp(`^${source}$`).test(resource);
}

test("esbuild output contains valid MV3 manifest, entrypoints, and rc_wasm.wasm in dist/", () => {
  const distDir = path.join(resolveExtensionRoot(), "dist");
  assert.equal(fs.existsSync(distDir), true);

  for (const relPath of [
    "manifest.json",
    "background.js",
    "popup.js",
    "popup.html",
    "content.js",
    "webauthnMain.js",
    "offscreen.js",
    "offscreen.html",
    "reprompt.html",
    "reprompt.js",
    "reprompt.css",
    path.join("wasm", "rc_wasm.wasm"),
  ]) {
    const full = path.join(distDir, relPath);
    assert.equal(fs.existsSync(full), true, `missing build artifact: ${relPath}`);
    assert.ok(fs.statSync(full).size > 0, `empty build artifact: ${relPath}`);
  }

  const manifest = JSON.parse(
    fs.readFileSync(path.join(distDir, "manifest.json"), "utf8"),
  ) as Record<string, unknown>;

  assert.equal(manifest.manifest_version, 3);
  assert.deepEqual(manifest.permissions, [
    "nativeMessaging",
    "storage",
    "alarms",
    "activeTab",
    "tabs",
    "webNavigation",
    "offscreen",
    "clipboardWrite",
  ]);
  assert.deepEqual(manifest.content_security_policy, {
    extension_pages: "script-src 'self' 'wasm-unsafe-eval'; object-src 'self'",
  });

  const commands = manifest.commands as Record<
    string,
    { suggested_key?: Record<string, string> }
  >;
  assert.equal(commands["quick-fill"]?.suggested_key?.default, "Ctrl+Shift+L");
  assert.equal(commands["quick-fill"]?.suggested_key?.mac, "Command+Shift+L");

  const background = manifest.background as { service_worker?: string; type?: string };
  assert.equal(background.service_worker, "background.js");
  assert.equal(background.type, "module");

  const action = manifest.action as { default_popup?: string };
  assert.equal(action.default_popup, "popup.html");

  const contentScripts = manifest.content_scripts as Array<{
    js?: string[];
    run_at?: string;
    world?: string;
    all_frames?: boolean;
  }>;
  assert.ok(contentScripts[0]?.js?.includes("content.js"));
  const mainScript = contentScripts.find((entry) => entry.js?.includes("webauthnMain.js"));
  assert.ok(mainScript);
  assert.equal(mainScript.world, "MAIN");
  assert.equal(mainScript.run_at, "document_start");
  assert.equal(mainScript.all_frames, true);

  const contentJs = fs.readFileSync(path.join(distDir, "content.js"), "utf8");
  assert.equal(/\bexport\s/.test(contentJs), false);

  const webauthnMainJs = fs.readFileSync(path.join(distDir, "webauthnMain.js"), "utf8");
  assert.equal(/\bexport\s/.test(webauthnMainJs), false);

  const webAccessibleResources = (manifest.web_accessible_resources ?? []) as Array<{
    resources?: string[];
  }>;
  for (const entry of webAccessibleResources) {
    for (const pattern of entry.resources ?? []) {
      assert.equal(
        resourcePatternMatches(pattern, "reprompt.html"),
        false,
        `web_accessible_resources pattern ${pattern} exposes reprompt.html`,
      );
    }
  }

  const wasmBytes = fs.readFileSync(path.join(distDir, "wasm", "rc_wasm.wasm"));
  assert.equal(wasmBytes[0], 0x00);
  assert.equal(wasmBytes[1], 0x61);
  assert.equal(wasmBytes[2], 0x73);
  assert.equal(wasmBytes[3], 0x6d);
});

test("build copies the bundled popup icon files", () => {
  const distDir = path.join(resolveExtensionRoot(), "dist");
  const srcDir = path.join(resolveExtensionRoot(), "src", "popup", "icons");
  const names = fs.readdirSync(srcDir).filter((f) => f.endsWith(".svg"));
  assert.ok(names.length > 0);
  for (const name of names) {
    const copied = path.join(distDir, "icons", "ui", name);
    assert.equal(fs.existsSync(copied), true, `missing ${copied}`);
  }
});
