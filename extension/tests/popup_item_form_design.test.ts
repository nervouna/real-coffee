import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import { MockDocument, MockElement, MockEvent, installDomGlobals } from "./content/domShim.ts";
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

function login(over: Partial<VaultItem> = {}): VaultItem {
  return {
    id: "f-1",
    organizationId: null,
    folderId: "folder-1",
    cipherType: "login",
    name: "GitHub",
    notes: "n",
    favorite: false,
    reprompt: null,
    fields: [
      { name: "Scope", fieldType: "text", value: "read", linkedId: null },
      { name: "Flag", fieldType: "boolean", value: "true", linkedId: null },
    ],
    login: { username: "octocat", password: "hunter2", totp: null, uris: [] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...over,
  };
}

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setImmediate(resolve));
}

async function open(items: VaultItem[]): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status: unlocked,
    items,
    activeTab: { id: 3, url: "https://github.com/login", title: "tab" },
    folders: [{ id: "folder-1", name: "Personal", creationDate: null, revisionDate: null }],
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await settle();
  await controller.setActiveViewTab("vault");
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

function button(root: MockElement, name: string): MockElement {
  const found = root
    .querySelectorAll("button")
    .find((b) => b.textContent === name || b.getAttribute("aria-label") === name);
  assert.ok(found, `button ${name} not rendered`);
  return found;
}

function click(node: MockElement): void {
  node.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

function assertEveryInputLabelled(root: MockElement): void {
  const controls = root.querySelectorAll("input, select, textarea");
  assert.ok(controls.length > 0);
  for (const control of controls) {
    assert.ok(control.id, `a ${control.tagName} has no id`);
    const labels = root
      .querySelectorAll("label")
      .filter((l) => l.getAttribute("for") === control.id);
    assert.equal(labels.length, 1, `${control.id} needs exactly one bound label`);
    assert.ok((labels[0]?.textContent ?? "").trim().length > 0, `${control.id} label is empty`);
  }
}

test("the new login form labels every input and groups the fields in cards", async () => {
  const h = await open([login()]);
  try {
    h.controller.openCreateItem("createLogin");
    await settle();
    assertEveryInputLabelled(h.root);
    const cards = h.root.querySelectorAll(".card");
    assert.ok(cards.length >= 2);
    for (const id of ["item-name", "item-username", "item-password", "item-uris", "item-notes"]) {
      const input = h.root.querySelector(`#${id}`);
      assert.ok(input, id);
      assert.ok(input.closest(".card"), `${id} is inside a card`);
    }
    assert.ok(h.root.querySelector("#item-favorite")?.closest(".card"));
  } finally {
    h.teardown();
  }
});

test("the edit form labels the custom field inputs, selects and checkboxes", async () => {
  const target = login();
  const h = await open([target]);
  try {
    await h.controller.openItemDetail(target.id);
    await settle();
    const detail = h.controller.getState().selectedItem;
    assert.ok(detail);
    h.controller.openEditItem(detail);
    await settle();
    assertEveryInputLabelled(h.root);
    assert.ok(h.root.querySelector("#item-folder"));
    assert.ok(h.root.querySelector("#item-field-0-name")?.closest(".card"));
    click(button(h.root, "+ Add Field"));
    await settle();
    assertEveryInputLabelled(h.root);
    assert.ok(h.root.querySelector("#item-field-2-value"));
  } finally {
    h.teardown();
  }
});

test("item form controls use the system buttons and keep their behaviour", async () => {
  const h = await open([login()]);
  try {
    h.controller.openCreateItem("createLogin");
    await settle();
    const save = button(h.root, "Create Item");
    assert.equal(save.getAttribute("type"), "submit");
    assert.ok(save.classList.contains("btn-primary"));
    const cancel = button(h.root, "Cancel");
    assert.ok(!cancel.classList.contains("btn-primary"));
    assert.ok(cancel.classList.contains("btn"));
    const generate = button(h.root, "Generate");
    assert.equal(generate.getAttribute("title"), "Generate");
    assert.ok(generate.classList.contains("ib"));
    assert.equal(generate.querySelectorAll(".icon.icon-refresh").length, 1);
    const add = button(h.root, "+ Add Field");
    assert.equal(add.getAttribute("title"), "+ Add Field");
    assert.equal(add.querySelectorAll(".icon.icon-plus").length, 1);
    assert.ok(h.root.querySelector("#item-favorite")?.classList.contains("switch"));
    click(cancel);
    await settle();
    assert.equal(h.controller.getState().itemFormMode, "none");
  } finally {
    h.teardown();
  }
});

test("the inline reprompt is a card holding the labelled master-password field", async () => {
  const guarded = login({ id: "r-1", reprompt: 1 });
  const h = await open([guarded]);
  try {
    await h.controller.copyItemPassword("r-1");
    await settle();
    const input = h.root.querySelector("#reprompt-master-password");
    assert.ok(input);
    const card = input.closest(".card");
    assert.ok(card, "master-password field is inside a card");
    const label = card.querySelector("label.field-label");
    assert.equal(label?.getAttribute("for"), "reprompt-master-password");
    assertEveryInputLabelled(h.root);
    assert.ok(button(h.root, "Continue").classList.contains("btn-primary"));
    const cancel = button(h.root, "Cancel");
    assert.ok(!cancel.classList.contains("btn-primary"));
    click(cancel);
    await settle();
    assert.equal(h.controller.getState().reprompt, null);
  } finally {
    h.teardown();
  }
});
