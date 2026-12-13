import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import { renderVaultView } from "../src/popup/views/vaultView.ts";
import type { VaultField, VaultItem } from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockKeyboardEvent,
  MockTextNode,
  installDomGlobals,
} from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const SECRET = "sk-live-secret-999";
const MARKER: VaultField = {
  name: "Real Coffee kind",
  fieldType: "text",
  value: "api-credential",
  linkedId: null,
};

const unlocked = {
  status: "unlocked" as const,
  transport: "wasm" as const,
  nativeAvailable: false,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

function credential(fields: VaultField[], expiry: string | null): VaultItem {
  return {
    id: "api-1",
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: "Stripe key",
    notes: "rotate quarterly",
    favorite: false,
    reprompt: null,
    fields,
    login: {
      username: "key-id-42",
      password: SECRET,
      totp: "JBSWY3DPEHPK3PXP",
      uris: [{ uri: "https://api.stripe.example/v1", matchType: 3 }],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    isApiCredential: true,
    apiCredentialExpiry: expiry,
  };
}

const scope: VaultField = { name: "Scope", fieldType: "text", value: "read-only", linkedId: null };
const signing: VaultField = {
  name: "Signing secret",
  fieldType: "hidden",
  value: "hidden-extra",
  linkedId: null,
};
const expires = (value: string): VaultField => ({
  name: "Expires",
  fieldType: "text",
  value,
  linkedId: null,
});

function allElements(root: MockElement): MockElement[] {
  return [root, ...root.children.flatMap(allElements)];
}

type ValueElement = MockElement & { value: string };

function byId(root: MockElement, id: string): ValueElement {
  const found = allElements(root).find((node) => node.id === id);
  assert.ok(found, `element ${id} not rendered`);
  return found as ValueElement;
}

function hasId(root: MockElement, id: string): boolean {
  return allElements(root).some((node) => node.id === id);
}

function fill(root: MockElement, id: string, value: string): void {
  const node = byId(root, id);
  node.value = value;
  node.dispatchEvent(new MockEvent("input", { bubbles: true }));
}

function click(root: MockElement, text: string): void {
  const found = allElements(root).find(
    (node) =>
      node.tagName === "BUTTON" &&
      (node.textContent === text || node.getAttribute("aria-label") === text),
  );
  assert.ok(found, `button ${text} not rendered`);
  found.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

function menuOf(root: MockElement): MockElement | null {
  return allElements(root).find((node) => node.getAttribute("role") === "menu") ?? null;
}

function submit(root: MockElement): void {
  const form = allElements(root).find((node) => node.tagName === "FORM");
  assert.ok(form, "form not rendered");
  form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
}

function view(controller: PopupController): MockElement {
  return renderVaultView(controller.getState(), controller) as unknown as MockElement;
}

function withDom(run: () => Promise<void>): () => Promise<void> {
  return async () => {
    const restore = installDomGlobals();
    const doc = new MockDocument();
    (doc as unknown as { createTextNode: (data: string) => MockTextNode }).createTextNode = (
      data,
    ) => new MockTextNode(data);
    const g = globalThis as Record<string, unknown>;
    const prevDocument = g.document;
    g.document = doc;
    try {
      await run();
    } finally {
      g.document = prevDocument;
      restore();
    }
  };
}

async function openEditor(item: VaultItem) {
  const mock = createMockPopupEnv({ status: unlocked, items: [item] });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.openItemDetail(item.id);
  const detail = controller.getState().selectedItem;
  assert.ok(detail);
  controller.openEditItem(detail);
  return { mock, controller };
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setImmediate(resolve));
}

function updates(requests: RuntimeRequest[]) {
  return requests.filter(
    (r): r is Extract<RuntimeRequest, { type: "vault:updateItem" }> => r.type === "vault:updateItem",
  );
}

function builderRequests(requests: RuntimeRequest[]) {
  return requests.filter(
    (r): r is Extract<RuntimeRequest, { type: "vault:createApiCredential" }> =>
      r.type === "vault:createApiCredential",
  );
}

test(
  "the vault toolbar has one + New entry and no + API Credential button",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.setActiveViewTab("vault");
    const list = view(controller);
    const buttons = allElements(list).filter((node) => node.tagName === "BUTTON");
    assert.equal(buttons.filter((b) => b.getAttribute("aria-label") === "+ New").length, 1);
    assert.ok(!buttons.some((b) => b.textContent === "+ API Credential"));
    assert.ok(!buttons.some((b) => b.textContent === "+ Item"));
    assert.equal(menuOf(list), null);
  }),
);

test(
  "the + New list offers exactly Login, Secure Note and API Credential",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    const list = view(controller);
    click(list, "+ New");
    const menu = menuOf(list);
    assert.ok(menu);
    assert.deepEqual(
      allElements(menu)
        .filter((node) => node.tagName === "BUTTON")
        .map((b) => b.textContent),
      ["Login", "Secure Note", "API Credential"],
    );
  }),
);

for (const [entry, mode, title] of [
  ["Login", "createLogin", "New Login"],
  ["Secure Note", "createSecureNote", "New Secure Note"],
  ["API Credential", "createApiCredential", "New API Credential"],
] as const) {
  test(
    `choosing ${entry} from + New opens the form in ${mode} titled ${title}`,
    withDom(async () => {
      const mock = createMockPopupEnv({ status: unlocked, items: [] });
      const controller = new PopupController(mock.env);
      await controller.initialize();
      const list = view(controller);
      click(list, "+ New");
      const menu = menuOf(list);
      assert.ok(menu);
      click(menu, entry);
      assert.equal(controller.getState().itemFormMode, mode);
      const form = view(controller);
      assert.ok(allElements(form).some((n) => n.tagName === "H2" && n.textContent === title));
      assert.ok(!hasId(form, "item-type"));
      assert.ok(!form.textContent.includes("Item Type"));
    }),
  );
}

test(
  "the + New list opens with Tab-reachable entries, Enter activates one and Escape closes it",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    const list = view(controller);
    click(list, "+ New");
    let menu = menuOf(list);
    assert.ok(menu);
    const entries = allElements(menu).filter((node) => node.tagName === "BUTTON");
    assert.ok(entries.every((b) => b.getAttribute("tabindex") !== "-1"));
    const toggle = allElements(list).find((n) => n.getAttribute("aria-label") === "+ New");
    assert.equal(toggle?.getAttribute("aria-expanded"), "true");
    entries[0]?.dispatchEvent(new MockKeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    assert.equal(menuOf(list), null);
    assert.equal(toggle?.getAttribute("aria-expanded"), "false");
    assert.equal(controller.getState().itemFormMode, "none");

    click(list, "+ New");
    menu = menuOf(list);
    assert.ok(menu);
    const secureNote = allElements(menu).find((n) => n.textContent === "Secure Note");
    assert.ok(secureNote);
    secureNote.dispatchEvent(new MockKeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
    assert.equal(controller.getState().itemFormMode, "createSecureNote");
  }),
);

test(
  "a Secure Note opened through + New is saved as a secure-note create",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    const list = view(controller);
    click(list, "+ New");
    const menu = menuOf(list);
    assert.ok(menu);
    click(menu, "Secure Note");
    const form = view(controller);
    fill(form, "item-name", "Wifi");
    fill(form, "item-notes", "router pin");
    submit(form);
    await settle();
    const created = mock.calls.runtimeRequests.filter(
      (r): r is Extract<RuntimeRequest, { type: "vault:createItem" }> => r.type === "vault:createItem",
    );
    assert.equal(created.length, 1);
    assert.equal(created[0]?.item.cipherType, "secureNote");
    assert.equal(created[0]?.item.name, "Wifi");
  }),
);

test(
  "no create or edit form renders the item type select",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    for (const mode of ["createLogin", "createSecureNote", "createApiCredential"] as const) {
      controller.openCreateItem(mode);
      assert.ok(!hasId(view(controller), "item-type"), mode);
      controller.cancelItemForm();
    }
    const { controller: editing } = await openEditor(credential([MARKER], null));
    assert.ok(!hasId(view(editing), "item-type"));
  }),
);

test(
  "the API credential form opened through + New has the credential labels",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.setActiveViewTab("vault");
    const list = view(controller);
    click(list, "+ New");
    const menu = menuOf(list);
    assert.ok(menu);
    click(menu, "API Credential");
    assert.equal(controller.getState().itemFormMode, "createApiCredential");
    const form = view(controller);
    const text = form.textContent;
    for (const label of ["Credential", "Key ID", "Endpoint", "Expires", "Notes"]) {
      assert.ok(text.includes(label), `label ${label} missing`);
    }
    assert.ok(hasId(form, "item-expiry"));
    assert.ok(!hasId(form, "item-totp"));
    assert.ok(!hasId(form, "item-type"));
    click(form, "Generate");
    await settle();
    assert.equal(byId(view(controller), "item-password").value, "Generated-Password-99!");
  }),
);

test(
  "creating an API credential sends the builder request and never the marker",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    controller.openCreateItem("createApiCredential");
    const form = view(controller);
    fill(form, "item-name", "  Stripe  ");
    fill(form, "item-password", SECRET);
    fill(form, "item-username", "key-id-42");
    fill(form, "item-uris", "https://api.stripe.example/v1");
    fill(form, "item-expiry", "2027-03-01");
    fill(form, "item-notes", "rotate quarterly");
    click(form, "+ Add Field");
    fill(form, "item-field-0-name", "Scope");
    fill(form, "item-field-0-value", "read-only");
    click(form, "+ Add Field");
    fill(form, "item-field-1-name", "Signing secret");
    fill(form, "item-field-1-value", "hidden-extra");
    byId(form, "item-field-1-type").value = "hidden";
    byId(form, "item-field-1-type").dispatchEvent(new MockEvent("change", { bubbles: true }));
    submit(form);
    await settle();

    const requests = mock.calls.runtimeRequests;
    assert.ok(!requests.some((r) => r.type === "vault:createItem"));
    const [created] = builderRequests(requests);
    assert.ok(created);
    assert.equal(created.item.name, "Stripe");
    assert.equal(created.item.expiry, "2027-03-01");
    assert.equal(created.item.notes, "rotate quarterly");
    assert.equal(created.item.login.username, "key-id-42");
    assert.equal(created.item.login.password, SECRET);
    assert.deepEqual(created.item.login.uris, [
      { uri: "https://api.stripe.example/v1", matchType: null },
    ]);
    assert.deepEqual(created.item.extraFields, [
      { name: "Scope", fieldType: "text", value: "read-only", linkedId: null },
      { name: "Signing secret", fieldType: "hidden", value: "hidden-extra", linkedId: null },
    ]);
    assert.ok(!JSON.stringify(created).includes("Real Coffee kind"));
    assert.equal(controller.getState().itemFormMode, "none");
  }),
);

test(
  "creating without an expiry sends null and a malformed expiry is refused before any request",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    controller.openCreateItem("createApiCredential");
    let form = view(controller);
    fill(form, "item-name", "Key");
    fill(form, "item-password", SECRET);
    fill(form, "item-expiry", "2027-02-30");
    submit(form);
    await settle();
    assert.equal(controller.getState().notice?.kind, "error");
    assert.equal(builderRequests(mock.calls.runtimeRequests).length, 0);
    assert.ok(!JSON.stringify(controller.getState().notice).includes(SECRET));

    form = view(controller);
    fill(form, "item-expiry", "");
    submit(form);
    await settle();
    assert.equal(builderRequests(mock.calls.runtimeRequests)[0]?.item.expiry, null);
  }),
);

test(
  "the editor hides the marker and the expiry field, and saving a changed expiry round-trips every other field",
  withDom(async () => {
    const original = [MARKER, expires("2027-01-01"), scope, signing];
    const { mock, controller } = await openEditor(credential(original, "2027-01-01"));
    const form = view(controller);
    assert.equal(byId(form, "item-expiry").value, "2027-01-01");
    assert.ok(!form.textContent.includes("Real Coffee kind"));
    assert.ok(!hasId(form, "item-field-0-name"));
    assert.ok(!hasId(form, "item-field-1-name"));
    assert.equal(byId(form, "item-field-2-name").value, "Scope");
    assert.ok(!hasId(form, "item-totp"));

    fill(form, "item-expiry", "2028-05-06");
    submit(form);
    await settle();

    const [update] = updates(mock.calls.runtimeRequests);
    assert.ok(update);
    assert.deepEqual(update.item.fields, [MARKER, expires("2028-05-06"), scope, signing]);
    assert.equal(update.item.login?.totp, "JBSWY3DPEHPK3PXP");
    assert.equal(update.item.login?.password, SECRET);
    assert.deepEqual(update.item.login?.uris, [
      { uri: "https://api.stripe.example/v1", matchType: 3 },
    ]);
    const saved = controller.getState().selectedItem;
    assert.equal(saved?.apiCredentialExpiry, "2028-05-06");
    assert.ok(saved?.fields.some((f) => f.name === "Real Coffee kind"));
  }),
);

test(
  "an unchanged expiry leaves the fields as they were",
  withDom(async () => {
    const original = [scope, MARKER, expires("2027-01-01"), signing];
    const { mock, controller } = await openEditor(credential(original, "2027-01-01"));
    submit(view(controller));
    await settle();
    assert.deepEqual(updates(mock.calls.runtimeRequests)[0]?.item.fields, original);
  }),
);

test(
  "setting an expiry on a malformed Expires value rewrites it in place and adds no second field",
  withDom(async () => {
    const original = [scope, MARKER, expires("next quarter"), signing];
    const { mock, controller } = await openEditor(credential(original, null));
    const form = view(controller);
    assert.equal(byId(form, "item-expiry").value, "next quarter");
    fill(form, "item-expiry", "2027-09-09");
    submit(form);
    await settle();
    const [update] = updates(mock.calls.runtimeRequests);
    assert.deepEqual(update?.item.fields, [scope, MARKER, expires("2027-09-09"), signing]);
    const found = update?.item.fields?.filter((f) => f.name?.toLowerCase() === "expires");
    assert.equal(found?.length, 1);
  }),
);

test(
  "an unchanged malformed Expires value is saved as is, and a case variant stays in place",
  withDom(async () => {
    const odd: VaultField = { name: "EXPIRES", fieldType: "text", value: "soon", linkedId: null };
    const original = [MARKER, odd, scope];
    const { mock, controller } = await openEditor(credential(original, null));
    submit(view(controller));
    await settle();
    assert.deepEqual(updates(mock.calls.runtimeRequests)[0]?.item.fields, original);
  }),
);

test(
  "a malformed typed expiry is refused on edit and nothing is sent",
  withDom(async () => {
    const { mock, controller } = await openEditor(
      credential([MARKER, expires("2027-01-01")], "2027-01-01"),
    );
    const form = view(controller);
    fill(form, "item-expiry", "01/02/2027");
    submit(form);
    await settle();
    assert.equal(updates(mock.calls.runtimeRequests).length, 0);
    assert.equal(controller.getState().notice?.kind, "error");
    assert.equal(controller.getState().itemFormMode, "editItem");
  }),
);

test(
  "clearing the expiry removes the Expires field and typing one adds it when absent",
  withDom(async () => {
    const first = await openEditor(
      credential([MARKER, expires("2027-01-01"), scope], "2027-01-01"),
    );
    fill(view(first.controller), "item-expiry", "");
    submit(view(first.controller));
    await settle();
    assert.deepEqual(updates(first.mock.calls.runtimeRequests)[0]?.item.fields, [MARKER, scope]);

    const second = await openEditor(credential([MARKER, scope], null));
    const bare = view(second.controller);
    assert.equal(byId(bare, "item-expiry").value, "");
    fill(bare, "item-expiry", "2029-01-02");
    submit(bare);
    await settle();
    assert.deepEqual(updates(second.mock.calls.runtimeRequests)[0]?.item.fields, [
      MARKER,
      scope,
      expires("2029-01-02"),
    ]);

    const third = await openEditor(credential([MARKER, scope], null));
    submit(view(third.controller));
    await settle();
    assert.deepEqual(updates(third.mock.calls.runtimeRequests)[0]?.item.fields, [MARKER, scope]);
  }),
);

test(
  "a custom field named Expires next to the expiry is refused at save, whatever its case or padding",
  withDom(async () => {
    for (const name of ["Expires", "expires", "  EXPIRES "]) {
      const { mock, controller } = await openEditor(
        credential([MARKER, expires("2027-01-01"), scope], "2027-01-01"),
      );
      const form = view(controller);
      click(form, "+ Add Field");
      fill(form, "item-field-3-name", name);
      fill(form, "item-field-3-value", "2030-01-01");
      submit(form);
      await settle();
      assert.equal(updates(mock.calls.runtimeRequests).length, 0, name);
      assert.equal(controller.getState().notice?.kind, "error");
    }

    const created = createMockPopupEnv({ status: unlocked, items: [] });
    const controller = new PopupController(created.env);
    await controller.initialize();
    controller.openCreateItem("createApiCredential");
    const form = view(controller);
    fill(form, "item-name", "Key");
    click(form, "+ Add Field");
    fill(form, "item-field-0-name", "Expires");
    fill(form, "item-field-0-value", "2030-01-01");
    submit(form);
    await settle();
    assert.equal(builderRequests(created.calls.runtimeRequests).length, 0);
    assert.equal(controller.getState().notice?.kind, "error");
  }),
);

test(
  "removing a visible field keeps the marker and expiry fields attached to the right rows",
  withDom(async () => {
    const { mock, controller } = await openEditor(
      credential([scope, MARKER, expires("2027-01-01"), signing], "2027-01-01"),
    );
    let form = view(controller);
    const removeButtons = allElements(form).filter(
      (node) => node.tagName === "BUTTON" && node.textContent === "Remove",
    );
    assert.equal(removeButtons.length, 2);
    removeButtons[0]?.dispatchEvent(new MockEvent("click", { bubbles: true }));
    form = view(controller);
    fill(form, "item-expiry", "2030-04-05");
    submit(form);
    await settle();
    assert.deepEqual(updates(mock.calls.runtimeRequests)[0]?.item.fields, [
      MARKER,
      expires("2030-04-05"),
      signing,
    ]);
  }),
);

test(
  "a plain login still edits with the login form",
  withDom(async () => {
    const plain = credential([scope], null);
    plain.isApiCredential = false;
    const { controller } = await openEditor(plain);
    const form = view(controller);
    assert.ok(hasId(form, "item-totp"));
    assert.ok(!hasId(form, "item-expiry"));
  }),
);
