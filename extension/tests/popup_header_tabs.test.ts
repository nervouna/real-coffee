import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { PopupTab } from "../src/popup/types.ts";
import type { VaultStatus } from "../src/shared/types.ts";
import { MockDocument, MockElement, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const unlockedStatus: VaultStatus = {
  status: "unlocked",
  transport: "native",
  nativeAvailable: true,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

const lockedStatus: VaultStatus = { ...unlockedStatus, status: "locked" };

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

function mount(status: VaultStatus): Harness {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({ status, items: [] });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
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

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
}

function header(root: MockElement): MockElement {
  const found = root.querySelector("header");
  assert.ok(found, "no header");
  return found;
}

function headerButtons(root: MockElement): MockElement[] {
  return header(root).querySelectorAll("button");
}

function tabs(root: MockElement): MockElement[] {
  return root.querySelectorAll('[role="tab"]');
}

test("tab row has This Site, Vault, Generator, Watchtower and an icon Settings tab", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    const all = tabs(h.root);
    assert.deepEqual(
      all.map((t) => t.getAttribute("aria-label") ?? t.textContent),
      ["This Site", "Vault", "Generator", "Watchtower", "Settings"],
    );
    const settings = all[4];
    assert.ok(settings);
    assert.equal(settings.getAttribute("aria-label"), "Settings");
    assert.equal(settings.getAttribute("title"), "Settings");
    assert.equal(settings.textContent, "");
    assert.equal(settings.querySelectorAll(".icon.icon-gear").length, 1);
    for (const t of all.slice(0, 4)) {
      assert.ok(t.textContent.length > 0);
    }
  } finally {
    h.teardown();
  }
});

test("selecting each tab sets activeViewTab and aria-selected", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    const expected: PopupTab[] = ["matches", "vault", "generator", "watchtower", "settings"];
    for (let i = 0; i < expected.length; i += 1) {
      const target = tabs(h.root)[i];
      assert.ok(target);
      target.click();
      await settle();
      assert.equal(h.controller.getState().activeViewTab, expected[i]);
      const selected = tabs(h.root).map((t) => t.getAttribute("aria-selected"));
      assert.deepEqual(
        selected,
        expected.map((_, idx) => (idx === i ? "true" : "false")),
      );
    }
  } finally {
    h.teardown();
  }
});

test("unlocked header has icon-only Sync and Lock buttons and no account line", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    const buttons = headerButtons(h.root);
    assert.deepEqual(
      buttons.map((b) => b.getAttribute("aria-label")),
      ["Sync", "Lock"],
    );
    for (const b of buttons) {
      assert.equal(b.textContent, "");
      assert.equal(b.getAttribute("title"), b.getAttribute("aria-label"));
      assert.ok(b.classList.contains("ib"));
    }
    assert.equal(header(h.root).querySelectorAll(".account-line").length, 0);
    assert.ok(!header(h.root).textContent.includes("alice@example.com"));
    assert.equal(header(h.root).querySelectorAll(".chip").length, 1);
    assert.ok(header(h.root).textContent.includes("Desktop Bridge"));
  } finally {
    h.teardown();
  }
});

test("Sync keeps its busy state as a disabled button named Syncing", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    const pending = h.controller.sync();
    const busy = headerButtons(h.root)[0];
    assert.ok(busy);
    assert.equal(busy.getAttribute("aria-label"), "Syncing...");
    assert.equal((busy as unknown as HTMLButtonElement).disabled, true);
    await pending;
    await settle();
    const idle = headerButtons(h.root)[0];
    assert.ok(idle);
    assert.equal(idle.getAttribute("aria-label"), "Sync");
    assert.equal((idle as unknown as HTMLButtonElement).disabled, false);
  } finally {
    h.teardown();
  }
});

test("before unlock the header has one Settings button that toggles showSettingsInAuth", async () => {
  const h = mount(lockedStatus);
  try {
    await settle();
    let buttons = headerButtons(h.root);
    assert.equal(buttons.length, 1);
    assert.equal(buttons[0]?.getAttribute("aria-label"), "Settings");
    assert.equal(buttons[0]?.textContent, "");
    assert.equal(buttons[0]?.getAttribute("aria-pressed"), "false");
    assert.equal(header(h.root).querySelectorAll(".account-line").length, 0);
    buttons[0]?.click();
    await settle();
    assert.equal(h.controller.getState().showSettingsInAuth, true);
    buttons = headerButtons(h.root);
    assert.equal(buttons.length, 1);
    assert.equal(buttons[0]?.getAttribute("aria-pressed"), "true");
    assert.ok(buttons[0]?.classList.contains("on"));
    buttons[0]?.click();
    await settle();
    assert.equal(h.controller.getState().showSettingsInAuth, false);
  } finally {
    h.teardown();
  }
});

function topLevelClasses(root: MockElement): string[] {
  return root.children.map((c) => (c as MockElement).tagName.toLowerCase() + "." + (c as MockElement).className);
}

test("header and tab row are full-width siblings above a padded content wrapper", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    assert.deepEqual(topLevelClasses(h.root), ["header.topbar", "nav.tabs", "div.content"]);
    const content = h.root.querySelector(".content");
    assert.ok(content);
    assert.equal(content.children.length, 1);
    for (const index of [1, 2, 3, 4]) {
      tabs(h.root)[index]?.click();
      await settle();
      assert.deepEqual(topLevelClasses(h.root), ["header.topbar", "nav.tabs", "div.content"]);
      assert.equal(h.root.querySelector(".content")?.children.length, 1);
    }
  } finally {
    h.teardown();
  }
});

test("locked auth view and settings sit inside the content wrapper", async () => {
  const h = mount(lockedStatus);
  try {
    await settle();
    assert.deepEqual(topLevelClasses(h.root), ["header.topbar", "div.content"]);
    headerButtons(h.root)[0]?.click();
    await settle();
    assert.deepEqual(topLevelClasses(h.root), ["header.topbar", "div.content"]);
  } finally {
    h.teardown();
  }
});
