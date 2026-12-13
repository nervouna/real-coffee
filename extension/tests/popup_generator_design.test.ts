import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultStatus } from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockHTMLInputElement,
  installDomGlobals,
} from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const unlocked: VaultStatus = {
  status: "unlocked",
  transport: "wasm",
  nativeAvailable: false,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setImmediate(resolve));
}

async function open(): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status: unlocked,
    activeTab: { id: 3, url: "https://github.com/login", title: "tab" },
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await settle();
  await controller.setActiveViewTab("generator");
  await settle();
  return {
    root,
    controller,
    teardown: () => {
      unmount();
      g.document = prevDocument;
      restore();
    },
  };
}

function click(node: MockElement): void {
  node.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

function input(root: MockElement, id: string): MockHTMLInputElement {
  const found = byId(root, id);
  assert.ok(found instanceof MockHTMLInputElement, `#${id} is not an input`);
  return found;
}

function byId(root: MockElement, id: string): MockElement {
  const found = root.querySelector(`#${id}`);
  assert.ok(found, `#${id} not rendered`);
  return found;
}

function button(root: MockElement, name: string): MockElement {
  const found = root
    .querySelectorAll("button")
    .find((b) => b.textContent === name || b.getAttribute("aria-label") === name);
  assert.ok(found, `button ${name} not rendered`);
  return found;
}

test("the generated password renders digits and symbols in their own elements inside a card", async () => {
  const h = await open();
  try {
    const value = byId(h.root, "generated-value");
    assert.equal(value.textContent, "Generated-Password-99!");
    assert.ok(value.closest(".card"));
    const digits = value.querySelectorAll(".gen-digit").map((n) => n.textContent);
    const symbols = value.querySelectorAll(".gen-symbol").map((n) => n.textContent);
    assert.equal(digits.join(""), "99");
    assert.equal(symbols.join(""), "--!");
  } finally {
    h.teardown();
  }
});

test("regenerate is an icon button with an accessible name and copy is the primary button", async () => {
  const h = await open();
  try {
    const regenerate = button(h.root, "Regenerate");
    assert.equal(regenerate.getAttribute("title"), "Regenerate");
    assert.equal(regenerate.querySelectorAll(".icon.icon-refresh").length, 1);
    assert.equal(regenerate.textContent, "");
    const copy = button(h.root, "Copy");
    assert.ok(copy.classList.contains("btn-primary"));
    assert.equal(copy.querySelectorAll(".icon.icon-copy").length, 1);
    assert.equal(copy.getAttribute("disabled"), null);
  } finally {
    h.teardown();
  }
});

test("the segmented control switches modes and regenerates as before", async () => {
  const h = await open();
  try {
    assert.ok(byId(h.root, "gen-length"));
    click(button(h.root, "EFF Passphrase"));
    await settle();
    assert.equal(h.controller.getState().generatorMode, "passphrase");
    assert.equal(
      byId(h.root, "generated-value").textContent,
      "correct-horse-battery-staple-coffee-9",
    );
    assert.ok(byId(h.root, "gen-words"));
    assert.equal(h.root.querySelector("#gen-length"), null);
    assert.ok(button(h.root, "EFF Passphrase").classList.contains("is-active"));
    click(button(h.root, "Password"));
    await settle();
    assert.equal(h.controller.getState().generatorMode, "password");
    assert.ok(byId(h.root, "gen-length"));
  } finally {
    h.teardown();
  }
});

test("length is a range slider with a live value", async () => {
  const h = await open();
  try {
    const slider = input(h.root, "gen-length");
    assert.equal(slider.getAttribute("type"), "range");
    assert.equal(slider.getAttribute("min"), "6");
    assert.equal(slider.getAttribute("max"), "128");
    const readout = byId(h.root, "gen-length-value");
    assert.equal(readout.textContent, slider.value);
    slider.value = "33";
    slider.dispatchEvent(new MockEvent("input", { bubbles: true }));
    assert.equal(byId(h.root, "gen-length-value").textContent, "33");
    assert.equal(h.controller.getState().passwordOptions.length, 20);
    slider.dispatchEvent(new MockEvent("change", { bubbles: true }));
    await settle();
    assert.equal(h.controller.getState().passwordOptions.length, 33);
  } finally {
    h.teardown();
  }
});

test("the four character sets are toggles that keep their states", async () => {
  const h = await open();
  try {
    const ids = ["gen-upper", "gen-lower", "gen-digits", "gen-symbols"];
    const names = ["Uppercase (A-Z)", "Lowercase (a-z)", "Digits (0-9)", "Symbols (!@#$)"];
    for (const [i, id] of ids.entries()) {
      const tog = byId(h.root, id);
      assert.equal(tog.tagName.toLowerCase(), "button");
      assert.ok(tog.classList.contains("tog"));
      assert.equal(tog.getAttribute("aria-pressed"), "true");
      assert.equal(tog.getAttribute("aria-label"), names[i]);
      assert.equal(tog.getAttribute("title"), names[i]);
    }
    assert.equal(byId(h.root, "gen-upper").closest(".toggles")?.querySelectorAll(".tog").length, 4);

    click(byId(h.root, "gen-digits"));
    await settle();
    let opts = h.controller.getState().passwordOptions;
    assert.equal(opts.digits.enabled, false);
    assert.equal(opts.uppercase.enabled, true);
    assert.equal(opts.lowercase.enabled, true);
    assert.equal(opts.symbols.enabled, true);
    assert.equal(byId(h.root, "gen-digits").getAttribute("aria-pressed"), "false");
    assert.equal(byId(h.root, "gen-upper").getAttribute("aria-pressed"), "true");

    click(byId(h.root, "gen-symbols"));
    await settle();
    click(byId(h.root, "gen-digits"));
    await settle();
    opts = h.controller.getState().passwordOptions;
    assert.equal(opts.digits.enabled, true);
    assert.equal(opts.symbols.enabled, false);
    assert.equal(byId(h.root, "gen-symbols").getAttribute("aria-pressed"), "false");
    assert.equal(byId(h.root, "gen-digits").getAttribute("aria-pressed"), "true");
  } finally {
    h.teardown();
  }
});

test("the remaining options keep their controls in the system look", async () => {
  const h = await open();
  try {
    const ambiguous = byId(h.root, "gen-ambiguous");
    assert.ok(ambiguous.classList.contains("switch"));
    assert.ok(ambiguous instanceof MockHTMLInputElement);
    (ambiguous as unknown as { checked: boolean }).checked = true;
    ambiguous.dispatchEvent(new MockEvent("change", { bubbles: true }));
    await settle();
    assert.equal(h.controller.getState().passwordOptions.excludeAmbiguous, true);

    click(button(h.root, "EFF Passphrase"));
    await settle();
    const words = input(h.root, "gen-words");
    assert.equal(words.getAttribute("type"), "range");
    assert.equal(byId(h.root, "gen-words-value").textContent, words.value);
    assert.ok(byId(h.root, "gen-separator").classList.contains("input"));
    assert.ok(byId(h.root, "gen-capitalize").classList.contains("switch"));
    assert.ok(byId(h.root, "gen-include-number").classList.contains("switch"));
    for (const id of ["gen-words", "gen-separator", "gen-capitalize", "gen-include-number"]) {
      const labels = h.root.querySelectorAll("label").filter((l) => l.getAttribute("for") === id);
      assert.equal(labels.length, 1, id);
    }
  } finally {
    h.teardown();
  }
});
