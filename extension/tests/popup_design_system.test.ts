import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { ICON_NAMES, icon, type IconName } from "../src/popup/views/dom.ts";
import { MockDocument, installDomGlobals } from "./content/domShim.ts";

type Assert<T extends true> = T;
type UnknownIconRejected = Assert<"nope" extends IconName ? false : true>;
type KnownIconAccepted = Assert<"bean" extends IconName ? true : false>;
export type IconTypeChecks = [UnknownIconRejected, KnownIconAccepted];

const popupDir = path.join(path.dirname(fileURLToPath(import.meta.url)), "..", "src", "popup");
const css = fs.readFileSync(path.join(popupDir, "popup.css"), "utf8");

const EXPECTED_ICONS = [
  "bean",
  "gear",
  "sync",
  "lock",
  "user",
  "key",
  "copy",
  "eye",
  "search",
  "plus",
  "back",
  "chev",
  "down",
  "ext",
  "refresh",
  "check",
  "finger",
  "star",
  "pencil",
];

const TOKENS = [
  "bg",
  "surface",
  "surface-2",
  "border",
  "border-strong",
  "text",
  "muted",
  "faint",
  "accent",
  "accent-text",
  "accent-soft",
  "ring",
  "ok",
  "ok-soft",
  "danger",
  "danger-soft",
  "warn",
  "warn-soft",
  "digit",
  "symbol",
  "shadow",
];

function withDocument<T>(run: (doc: MockDocument) => T): T {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prev = g.document;
  const doc = new MockDocument();
  g.document = doc;
  try {
    return run(doc);
  } finally {
    g.document = prev;
    restore();
  }
}

function blocks(): { light: string; dark: string } {
  const dark = css.match(/@media \(prefers-color-scheme: dark\) \{\s*:root \{([^}]*)\}/);
  const light = css.match(/:root \{([^}]*)\}/);
  assert.ok(light && dark, "light :root block and dark media block exist");
  return { light: light[1] ?? "", dark: dark[1] ?? "" };
}

function definedVars(block: string): Set<string> {
  return new Set([...block.matchAll(/--([a-z0-9-]+)\s*:/g)].map((m) => m[1] as string));
}

test("icon helper renders a decorative span in the test DOM", () => {
  withDocument(() => {
    const node = icon("bean");
    assert.equal(node.tagName, "SPAN");
    assert.ok(node.classList.contains("icon"));
    assert.ok(node.classList.contains("icon-bean"));
    assert.equal(node.getAttribute("aria-hidden"), "true");
  });
});

test("icon set is exactly the mockup set, one bundled svg file per name", () => {
  assert.deepEqual([...ICON_NAMES].sort(), [...EXPECTED_ICONS].sort());
  const files = fs
    .readdirSync(path.join(popupDir, "icons"))
    .filter((f) => f.endsWith(".svg"))
    .map((f) => f.replace(/\.svg$/, ""));
  assert.deepEqual(files.sort(), [...EXPECTED_ICONS].sort());
  for (const name of ICON_NAMES) {
    assert.match(css, new RegExp(`\\.icon-${name}\\s*\\{[^}]*icons/ui/${name}\\.svg`));
  }
});

test("light and dark themes define the same design tokens and no canvas", () => {
  const { light, dark } = blocks();
  for (const token of TOKENS) {
    assert.ok(definedVars(light).has(token), `light missing --${token}`);
    assert.ok(definedVars(dark).has(token), `dark missing --${token}`);
  }
  assert.ok(!css.includes("--canvas"));
  assert.match(light, /--accent:\s*#7b4a2b/i);
  assert.match(dark, /--accent:\s*#d39a6a/i);
});

test("every var(--x) used in popup.css is defined", () => {
  const defined = definedVars(css);
  for (const m of css.matchAll(/var\(--([a-z0-9-]+)/g)) {
    assert.ok(defined.has(m[1] as string), `undefined --${m[1]}`);
  }
});

test("status colours map onto the ok, danger, warn pairs and keep info readable", () => {
  const { light } = blocks();
  assert.match(light, /--success-bg:\s*var\(--ok-soft\)/);
  assert.match(light, /--success-text:\s*var\(--ok\)/);
  assert.match(light, /--error-bg:\s*var\(--danger-soft\)/);
  assert.match(light, /--error-text:\s*var\(--danger\)/);
  assert.match(light, /--warn-bg:\s*var\(--warn-soft\)/);
  assert.match(light, /--warn-text:\s*var\(--warn\)/);
  assert.match(light, /--info-bg:\s*var\(--surface-2\)/);
  assert.match(light, /--info-text:\s*var\(--text\)/);
});

test("shared control classes exist", () => {
  for (const selector of [
    ".btn",
    ".btn-primary",
    ".btn-sm",
    ".btn-block",
    ".ib",
    ".input-wrap",
    ".input-wrap .icon",
    ".card",
    ".item",
    ".cap",
    ".chip",
    ".switch",
    ".seg-btn",
    ".tog",
  ]) {
    assert.ok(css.includes(`${selector} {`) || css.includes(`${selector},`), `missing ${selector}`);
  }
});

test("type scale, mono stack, radii and width", () => {
  assert.match(css, /ui-monospace/);
  assert.match(css, /width:\s*380px/);
  assert.match(css, /--radius-control:\s*8px/);
  assert.match(css, /--radius-card:\s*12px/);
  for (const size of ["11px", "12px", "13px", "15px"]) {
    assert.ok(css.includes(`font-size: ${size}`), `no ${size}`);
  }
});

function rule(selector: string): string {
  const escaped = selector.replace(/[.]/g, "\\.");
  const match = css.match(new RegExp(`(?:^|\\n)${escaped}\\s*\\{([^}]*)\\}`));
  assert.ok(match, `no rule ${selector}`);
  return match[1] as string;
}

test("header and tab row are flat full-width bars with a bottom border", () => {
  for (const selector of [".topbar", ".tabs"]) {
    const body = rule(selector);
    assert.match(body, /background:\s*var\(--surface\)/);
    assert.match(body, /border-bottom:\s*1px solid var\(--border\)/);
    assert.ok(!/border-radius/.test(body), `${selector} has a radius`);
    assert.ok(!/border:\s/.test(body), `${selector} has a card border`);
  }
  assert.match(rule(".topbar"), /height:\s*48px/);
  const app = rule(".app");
  assert.ok(!/padding/.test(app));
  assert.match(rule(".content"), /padding:\s*14px/);
});
