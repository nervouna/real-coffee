import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { build } from "esbuild";

const extensionDir = path.dirname(fileURLToPath(import.meta.url));
const distDir = path.join(extensionDir, "dist");
const wasmSrc = path.join(extensionDir, "wasm", "rc_wasm.wasm");

if (!fs.existsSync(wasmSrc)) {
  throw new Error(
    `Missing ${wasmSrc}. Run ./scripts/build-extension-wasm.sh before building the extension.`,
  );
}

fs.rmSync(distDir, { recursive: true, force: true });
fs.mkdirSync(path.join(distDir, "wasm"), { recursive: true });

const sharedBuildOptions = {
  bundle: true,
  platform: "browser",
  target: ["chrome120"],
  sourcemap: false,
  logLevel: "silent",
};

await Promise.all([
  build({
    ...sharedBuildOptions,
    format: "esm",
    entryPoints: [path.join(extensionDir, "src", "background", "index.ts")],
    outfile: path.join(distDir, "background.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "esm",
    entryPoints: [path.join(extensionDir, "src", "popup", "index.ts")],
    outfile: path.join(distDir, "popup.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "iife",
    entryPoints: [path.join(extensionDir, "src", "content", "index.ts")],
    outfile: path.join(distDir, "content.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "iife",
    entryPoints: [path.join(extensionDir, "src", "content", "webauthnMain.ts")],
    outfile: path.join(distDir, "webauthnMain.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "esm",
    entryPoints: [path.join(extensionDir, "src", "offscreen", "index.ts")],
    outfile: path.join(distDir, "offscreen.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "esm",
    entryPoints: [path.join(extensionDir, "src", "cardConsent", "index.ts")],
    outfile: path.join(distDir, "cardConsent.js"),
  }),
  build({
    ...sharedBuildOptions,
    format: "esm",
    entryPoints: [path.join(extensionDir, "src", "reprompt", "index.ts")],
    outfile: path.join(distDir, "reprompt.js"),
  }),
]);

const staticCopies = [
  [path.join(extensionDir, "manifest.json"), path.join(distDir, "manifest.json")],
  [
    path.join(extensionDir, "src", "popup", "popup.html"),
    path.join(distDir, "popup.html"),
  ],
  [
    path.join(extensionDir, "src", "popup", "popup.css"),
    path.join(distDir, "popup.css"),
  ],
  [
    path.join(extensionDir, "src", "offscreen", "offscreen.html"),
    path.join(distDir, "offscreen.html"),
  ],
  [
    path.join(extensionDir, "src", "cardConsent", "cardConsent.html"),
    path.join(distDir, "cardConsent.html"),
  ],
  [
    path.join(extensionDir, "src", "reprompt", "reprompt.html"),
    path.join(distDir, "reprompt.html"),
  ],
  [
    path.join(extensionDir, "src", "reprompt", "reprompt.css"),
    path.join(distDir, "reprompt.css"),
  ],
  ...fs
    .readdirSync(path.join(extensionDir, "src", "popup", "icons"))
    .filter((name) => name.endsWith(".svg"))
    .map((name) => [
      path.join(extensionDir, "src", "popup", "icons", name),
      path.join(distDir, "icons", "ui", name),
    ]),
  [wasmSrc, path.join(distDir, "wasm", "rc_wasm.wasm")],
  ...[16, 32, 48, 128].map((size) => [
    path.join(extensionDir, "icons", `icon-${size}.png`),
    path.join(distDir, "icons", `icon-${size}.png`),
  ]),
];

for (const [src, dst] of staticCopies) {
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  fs.copyFileSync(src, dst);
}
