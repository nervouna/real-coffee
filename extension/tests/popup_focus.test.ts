import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockHTMLInputElement,
  installDomGlobals,
} from "./content/domShim.ts";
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

const loginItem: VaultItem = {
  id: "login-1",
  organizationId: null,
  folderId: null,
  cipherType: "login",
  name: "GitHub",
  notes: null,
  favorite: false,
  reprompt: null,
  fields: [
    { name: "pin", fieldType: "text", value: "1234", linkedId: null },
    { name: "answer", fieldType: "hidden", value: "blue", linkedId: null },
    { name: "agree", fieldType: "boolean", value: "true", linkedId: null },
  ],
  login: {
    username: "octocat",
    password: "gh-secret-password",
    totp: "JBSWY3DPEHPK3PXP",
    uris: [{ uri: "https://github.com/login", matchType: 0 }],
  },
  secureNote: null,
  card: null,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

interface Harness {
  doc: MockDocument;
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
  const mock = createMockPopupEnv({
    status,
    items: [loginItem],
    folders: [{ id: "folder-1", name: "Work", creationDate: null, revisionDate: null }],
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  return {
    doc,
    root,
    controller,
    teardown: () => {
      unmount();
      g.document = prevDocument;
      restore();
    },
  };
}

function field(root: MockElement, id: string): MockHTMLInputElement {
  const found = root.querySelector(`#${id}`);
  assert.ok(found instanceof MockHTMLInputElement, `#${id} not rendered`);
  return found;
}

function typeInto(input: MockHTMLInputElement, value: string, caret: number): void {
  input.focus();
  input.value = value;
  input.setSelectionRange(caret, caret);
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
}

test("TOTP ticks on the Settings tab keep the focused input and never rebuild the root", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    await h.controller.loadTotpForItem(loginItem.id);
    await h.controller.setActiveViewTab("settings");
    await settle();
    assert.ok(Object.keys(h.controller.getState().totpByItemId).length > 0);

    const input = field(h.root, "set-server");
    typeInto(input, "https://typed.example", 7);
    const before = [...h.root.childNodes];

    for (let i = 0; i < 10; i += 1) {
      await h.controller.tickTotp();
    }

    assert.equal(h.controller.getState().totpByItemId[loginItem.id]?.remainingSeconds, 10);
    assert.ok(field(h.root, "set-server") === input, "the input was replaced");
    assert.ok(input.isConnected);
    assert.ok(h.doc.activeElement === input, "focus is not on the expected input");
    assert.equal(input.value, "https://typed.example");
    assert.equal(input.selectionStart, 7);
    assert.equal(input.selectionEnd, 7);
    assert.ok(
      h.root.childNodes.length === before.length && h.root.childNodes.every((node, i) => node === before[i]),
      "the root was rebuilt",
    );
  } finally {
    h.teardown();
  }
});

const noticeCases: Array<{
  name: string;
  status: VaultStatus;
  prepare: (controller: PopupController) => Promise<void>;
  fieldId: string;
}> = [
  {
    name: "vault",
    status: unlockedStatus,
    prepare: (controller) => controller.setActiveViewTab("vault"),
    fieldId: "vault-search-input",
  },
  {
    name: "settings",
    status: unlockedStatus,
    prepare: (controller) => controller.setActiveViewTab("settings"),
    fieldId: "set-server",
  },
  {
    name: "sign-in",
    status: { ...unlockedStatus, status: "signedOut", email: null, baseUrl: null },
    prepare: async () => undefined,
    fieldId: "signin-email",
  },
];

for (const scenario of noticeCases) {
  test(`a background notice keeps the focused ${scenario.name} input, value and selection`, async () => {
    const h = mount(scenario.status);
    try {
      await settle();
      await scenario.prepare(h.controller);
      await settle();

      const input = field(h.root, scenario.fieldId);
      typeInto(input, "typed value", 5);
      input.setSelectionRange(2, 5);
      assert.equal(h.root.querySelector(".notice"), null);

      await h.controller.copyText("", "password", false);
      await h.controller.copyText("", "password", false);

      assert.ok(h.root.querySelector(".notice"), "notice not rendered");
      const after = field(h.root, scenario.fieldId);
      assert.ok(h.doc.activeElement === after, "focus is not on the expected input");
      assert.equal(after.value, "typed value");
      assert.equal(after.selectionStart, 2);
      assert.equal(after.selectionEnd, 5);
    } finally {
      h.teardown();
    }
  });
}

test("every input, select and textarea in the item form has an id", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    await h.controller.setActiveViewTab("vault");
    h.controller.openEditItem(loginItem);
    await settle();

    assert.ok(h.root.querySelector("#item-name"), "item form not rendered");
    const controls = ["input", "select", "textarea"].flatMap((tag) =>
      h.root.querySelectorAll(tag),
    );
    assert.ok(controls.length > 10);
    assert.deepEqual(
      controls.filter((node) => node.id === "").map((node) => node.tagName),
      [],
    );
  } finally {
    h.teardown();
  }
});

test("a value the controller normalizes on change replaces the typed value and keeps focus", async () => {
  const h = mount(unlockedStatus);
  try {
    await settle();
    await h.controller.setActiveViewTab("generator");
    await settle();

    const input = field(h.root, "gen-length");
    typeInto(input, "256", 3);
    input.dispatchEvent(new MockEvent("change", { bubbles: true }));
    await settle();

    assert.equal(h.controller.getState().passwordOptions.length, 128);
    const rendered = field(h.root, "gen-length");
    assert.equal(rendered.value, "128");
    assert.ok(h.doc.activeElement === rendered, "focus is not on the expected input");
  } finally {
    h.teardown();
  }
});
