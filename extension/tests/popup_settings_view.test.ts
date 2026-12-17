import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultStatus } from "../src/shared/types.ts";
import { MockDocument, MockElement, MockEvent, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const unlockedStatus: VaultStatus = {
  status: "unlocked",
  transport: "wasm",
  nativeAvailable: false,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

const signedOutStatus: VaultStatus = {
  ...unlockedStatus,
  status: "signedOut",
  email: null,
};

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

function byId(root: MockElement, id: string): MockElement {
  const found = root.querySelector(`#${id}`);
  assert.ok(found, `#${id} not rendered`);
  return found;
}

function flip(root: MockElement, id: string): void {
  const box = byId(root, id) as unknown as { checked: boolean } & MockElement;
  box.checked = !box.checked;
  box.dispatchEvent(new MockEvent("change", { bubbles: true }));
}

const SWITCHES = [
  "set-autocopy-totp",
  "set-autofill-load",
  "set-inline-menu",
  "set-save-logins",
];

test("every former checkbox is a switch whose aria-checked follows the setting", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    await h.controller.setActiveViewTab("settings");
    await settle();
    assert.deepEqual(
      h.root.querySelectorAll('[role="switch"]').map((n) => n.id),
      SWITCHES,
    );
    for (const id of SWITCHES) {
      const node = byId(h.root, id);
      assert.equal(node.getAttribute("role"), "switch");
      assert.equal(node.getAttribute("type"), "checkbox");
      assert.ok(node.classList.contains("switch"));
    }
    assert.equal(h.root.querySelectorAll('input[type="checkbox"]:not([role="switch"])').length, 0);

    const initial = h.controller.getState();
    const expected = {
      "set-autocopy-totp": initial.preferences.autoCopyTotp,
      "set-autofill-load": initial.settings.autofillOnPageLoad,
      "set-inline-menu": initial.settings.showInlineMenu,
      "set-save-logins": initial.settings.askToSaveLogins,
    };
    for (const id of SWITCHES) {
      assert.equal(byId(h.root, id).getAttribute("aria-checked"), String(expected[id as keyof typeof expected]));
    }

    flip(h.root, "set-autocopy-totp");
    await settle();
    assert.equal(h.controller.getState().preferences.autoCopyTotp, !expected["set-autocopy-totp"]);
    assert.equal(
      byId(h.root, "set-autocopy-totp").getAttribute("aria-checked"),
      String(!expected["set-autocopy-totp"]),
    );

    flip(h.root, "set-autofill-load");
    await settle();
    assert.equal(h.controller.getState().settings.autofillOnPageLoad, !expected["set-autofill-load"]);
    assert.equal(
      byId(h.root, "set-autofill-load").getAttribute("aria-checked"),
      String(!expected["set-autofill-load"]),
    );

    flip(h.root, "set-inline-menu");
    await settle();
    assert.equal(h.controller.getState().settings.showInlineMenu, !expected["set-inline-menu"]);
    assert.equal(
      byId(h.root, "set-inline-menu").getAttribute("aria-checked"),
      String(!expected["set-inline-menu"]),
    );

    flip(h.root, "set-save-logins");
    await settle();
    assert.equal(h.controller.getState().settings.askToSaveLogins, !expected["set-save-logins"]);
    assert.equal(
      byId(h.root, "set-save-logins").getAttribute("aria-checked"),
      String(!expected["set-save-logins"]),
    );
  } finally {
    h.teardown();
  }
});

test("settings are cards of rows under section captions, with account email when unlocked", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    await h.controller.setActiveViewTab("settings");
    await settle();
    const caps = h.root.querySelectorAll(".cap").map((n) => n.textContent);
    assert.equal(caps[0], "Connection");
    assert.ok(caps.length >= 2);
    assert.ok(h.root.querySelectorAll(".set-row").length >= 8);
    const connection = h.root.querySelectorAll(".card")[0];
    assert.ok(connection);
    assert.ok(connection.textContent.includes("alice@example.com"));
    assert.ok(connection.querySelector("#set-server"));
    assert.ok(connection.querySelector("#set-transport"));
    assert.equal(h.root.querySelectorAll(".icon-down").length, 2);
  } finally {
    h.teardown();
  }
});

test("transport and server stay reachable and editable before unlock", async () => {
  const h = mount(signedOutStatus);
  try {
    await settle();
    h.controller.setShowSettingsInAuth(true);
    await settle();
    const caps = h.root.querySelectorAll(".cap").map((n) => n.textContent);
    assert.equal(caps[0], "Connection");
    const server = byId(h.root, "set-server") as unknown as { value: string } & MockElement;
    const transport = byId(h.root, "set-transport") as unknown as { value: string } & MockElement;
    assert.equal(server.value, h.controller.getState().settings.serverUrl);
    assert.equal(transport.value, h.controller.getState().settings.transportPreference);
    assert.equal(h.root.querySelector(".card")?.textContent.includes("@"), false);

    transport.value = "wasm";
    transport.dispatchEvent(new MockEvent("change", { bubbles: true }));
    await settle();
    assert.equal(h.controller.getState().settings.transportPreference, "wasm");

    const form = byId(h.root, "set-server").parentElement;
    assert.ok(form);
    const field = byId(h.root, "set-server") as unknown as { value: string } & MockElement;
    field.value = "https://other.example";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
    await settle();
    assert.equal(h.controller.getState().settings.serverUrl, "https://other.example");
  } finally {
    h.teardown();
  }
});

test("idle lock timeout is shown in standalone mode and replaced by a note in bridge mode", async () => {
  const standalone = mount(unlockedStatus);
  try {
    await standalone.controller.setActiveViewTab("settings");
    await settle();
    assert.ok(standalone.root.querySelector("#set-lock-timeout"));
    assert.equal(standalone.root.querySelector("#set-lock-note"), null);
  } finally {
    standalone.teardown();
  }
  const bridge = mount({ ...unlockedStatus, transport: "native", nativeAvailable: true });
  try {
    await bridge.controller.setActiveViewTab("settings");
    await settle();
    assert.equal(bridge.root.querySelector("#set-lock-timeout"), null);
    const note = byId(bridge.root, "set-lock-note");
    assert.ok(note.textContent.includes("Mac app"));
  } finally {
    bridge.teardown();
  }
});
