import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { buildSaveVaultItemInput, createItemFormDraft } from "../src/popup/itemForm.ts";
import { isOnlyTotpChanged, shouldSkipTotpTickRender } from "../src/popup/renderPolicy.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

function unlockedStatus(transport: "wasm" | "native" = "wasm"): VaultStatus {
  return {
    status: "unlocked",
    transport,
    nativeAvailable: transport === "native",
    email: "alice@example.com",
    baseUrl: "https://vault.example.test",
    canUnlockWithBiometrics: false,
    lastSyncAt: null,
    version: "0.1.0",
  };
}

function makeLogin(id: string, reprompt: number | null): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: "folder-9",
    cipherType: "login",
    name: `Item ${id}`,
    notes: null,
    favorite: false,
    reprompt,
    fields: [
      { name: "Flag", fieldType: "boolean", value: "true", linkedId: null },
      { name: "Linked user", fieldType: "linked", value: null, linkedId: 100 },
      { name: "Pin", fieldType: "hidden", value: "1234", linkedId: null },
    ],
    login: {
      username: "octocat",
      password: "gh-secret-password",
      totp: "JBSWY3DPEHPK3PXP",
      uris: [
        { uri: "https://github.com/login", matchType: 3 },
        { uri: "https://gist.github.com", matchType: 5 },
      ],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

const MASTER = "correct-master-password";

async function setup(options: { reprompt: number | null; transport?: "wasm" | "native" }) {
  const item = makeLogin("item-1", options.reprompt);
  const mock = createMockPopupEnv({
    status: unlockedStatus(options.transport),
    activeTab: { id: 42, url: "https://github.com/login", title: "GitHub" },
    matches: [makeSummary(item, true)],
    items: [item],
    onMessage: (req: RuntimeRequest) => {
      if (req.type === "vault:verifyMasterPassword") {
        return req.masterPassword === MASTER
          ? { ok: true, result: { verified: true } }
          : { ok: false, error: { code: "authFailed", message: `bad ${req.masterPassword}` } };
      }
      return undefined;
    },
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  return { controller, calls: mock.calls, item };
}

function typesOf(calls: { runtimeRequests: RuntimeRequest[] }): string[] {
  return calls.runtimeRequests.map((r) => r.type);
}

test("popup fill of a reprompt item waits for master password re-entry", async () => {
  const { controller, calls } = await setup({ reprompt: 1 });
  const before = calls.runtimeRequests.length;

  await controller.fillItem("item-1");
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
  assert.equal(calls.tabMessages.length, 0);
  assert.equal(
    typesOf(calls).slice(before).includes("vault:getItem"),
    false,
  );

  await controller.submitReprompt("wrong-master-password");
  assert.equal(controller.getState().reprompt?.busy, false);
  assert.ok(controller.getState().reprompt?.error);
  assert.equal(controller.getState().reprompt?.error?.includes("wrong-master-password"), false);
  assert.equal(calls.tabMessages.length, 0);

  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.equal(calls.tabMessages.length, 1);
  assert.equal(
    (calls.tabMessages[0]?.message as { password?: string }).password,
    "gh-secret-password",
  );
  assert.equal(controller.getState().notice?.kind, "success");
});

test("cancelling the reprompt performs no action", async () => {
  const { controller, calls } = await setup({ reprompt: 1 });
  await controller.copyItemPassword("item-1");
  assert.ok(controller.getState().reprompt);
  controller.cancelReprompt();
  assert.equal(controller.getState().reprompt, null);
  await controller.submitReprompt(MASTER);
  assert.equal(
    typesOf(calls).filter((t) => t === "clipboard:copy" || t === "vault:verifyMasterPassword").length,
    0,
  );
});

test("popup copy of a reprompt item password and TOTP require re-entry once per popup session", async () => {
  const { controller, calls } = await setup({ reprompt: 1 });

  await controller.copyItemPassword("item-1");
  assert.equal(typesOf(calls).includes("clipboard:copy"), false);
  await controller.submitReprompt(MASTER);
  const copies = calls.runtimeRequests.filter(
    (r): r is Extract<RuntimeRequest, { type: "clipboard:copy" }> => r.type === "clipboard:copy",
  );
  assert.equal(copies.length, 1);
  assert.equal(copies[0]?.text, "gh-secret-password");

  await controller.copyItemTotp("item-1");
  assert.equal(controller.getState().reprompt, null);
  assert.equal(
    calls.runtimeRequests.filter((r) => r.type === "clipboard:copy").length,
    2,
  );
});

test("opening a reprompt item detail requires the master password and keeps the item verified afterwards", async () => {
  const { controller, calls } = await setup({ reprompt: 1 });
  assert.equal(typesOf(calls).includes("vault:generateTotp"), false);
  await controller.openItemDetail("item-1");
  assert.equal(controller.getState().selectedItem, null);
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
  assert.equal(typesOf(calls).includes("vault:getItem"), false);
  assert.equal(typesOf(calls).includes("vault:generateTotp"), false);

  await controller.submitReprompt("wrong-master-password");
  assert.equal(controller.getState().selectedItem, null);
  assert.equal(typesOf(calls).includes("vault:getItem"), false);
  assert.equal(typesOf(calls).includes("vault:generateTotp"), false);

  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.equal(controller.getState().selectedItem?.id, "item-1");
  assert.equal(typesOf(calls).includes("vault:generateTotp"), true);

  const verifies = () => typesOf(calls).filter((t) => t === "vault:verifyMasterPassword").length;
  const verifiedCount = verifies();
  controller.toggleSecretReveal("password");
  await controller.copySelectedItemSecret("gh-secret-password", "password", true);
  await controller.copyItemPassword("item-1");
  await controller.copyItemTotp("item-1");
  await controller.fillItem("item-1");
  assert.equal(controller.getState().reprompt, null);
  assert.equal(verifies(), verifiedCount);
  assert.equal(typesOf(calls).filter((t) => t === "clipboard:copy").length, 3);
  assert.equal(calls.tabMessages.length, 1);

  const copiesBefore = typesOf(calls).filter((t) => t === "clipboard:copy").length;
  await controller.copySelectedItemSecret("octocat", "username", false);
  assert.equal(
    typesOf(calls).filter((t) => t === "clipboard:copy").length,
    copiesBefore + 1,
  );
});

test("a verified reprompt item prompts again after lock and a new unlock", async () => {
  const mock = createMockPopupEnv({
    status: unlockedStatus(),
    activeTab: { id: 42, url: "https://github.com/login", title: "GitHub" },
    matches: [makeSummary(makeLogin("item-1", 1), true)],
    items: [makeLogin("item-1", 1)],
    onMessage: (req: RuntimeRequest) =>
      req.type === "vault:verifyMasterPassword"
        ? { ok: true, result: { verified: true } }
        : undefined,
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.openItemDetail("item-1");
  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().selectedItem?.id, "item-1");

  await controller.lock();
  assert.equal(controller.getState().selectedItem, null);
  mock.setStatus(unlockedStatus());
  await controller.refreshStatus();
  await controller.openItemDetail("item-1");
  assert.equal(controller.getState().selectedItem, null);
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
});

test("over the desktop bridge opening a reprompt item detail is refused", async () => {
  const { controller, calls } = await setup({ reprompt: 1, transport: "native" });
  await controller.openItemDetail("item-1");
  const state = controller.getState();
  assert.equal(state.selectedItem, null);
  assert.equal(state.reprompt, null);
  assert.equal(state.notice?.kind, "error");
  assert.ok(state.notice?.message.includes("master password"));
  assert.equal(typesOf(calls).includes("vault:getItem"), false);
  assert.equal(typesOf(calls).includes("vault:generateTotp"), false);
});

function deferredVerifySetup() {
  const item = makeLogin("item-1", 1);
  const other = makeLogin("item-2", 1);
  const gates: Array<(ok: boolean) => void> = [];
  const mock = createMockPopupEnv({
    status: unlockedStatus(),
    activeTab: { id: 42, url: "https://github.com/login", title: "GitHub" },
    matches: [makeSummary(item, true), makeSummary(other, true)],
    items: [item, other],
    onMessage: (req: RuntimeRequest) => {
      if (req.type !== "vault:verifyMasterPassword") {
        return undefined;
      }
      return new Promise((resolve) => {
        gates.push((ok) =>
          resolve(
            ok
              ? { ok: true, result: { verified: true } }
              : { ok: false, error: { code: "authFailed", message: "bad" } },
          ),
        );
      });
    },
  });
  const controller = new PopupController(mock.env);
  return { controller, mock, gates };
}

test("a verification that resolves after lock performs nothing", async () => {
  const { controller, mock, gates } = deferredVerifySetup();
  await controller.initialize();
  await controller.copyItemPassword("item-1");
  const pending = controller.submitReprompt(MASTER);
  await controller.lock();
  assert.equal(controller.getState().reprompt, null);
  gates[0]?.(true);
  await pending;
  const types = mock.calls.runtimeRequests.map((r) => r.type);
  assert.equal(types.includes("clipboard:copy"), false);
  assert.equal(mock.calls.tabMessages.length, 0);
  assert.equal(controller.getState().reprompt, null);
});

test("a verification that resolves after lock does not open the item detail", async () => {
  const { controller, mock, gates } = deferredVerifySetup();
  await controller.initialize();
  await controller.openItemDetail("item-1");
  const pending = controller.submitReprompt(MASTER);
  await controller.lock();
  gates[0]?.(true);
  await pending;
  assert.equal(controller.getState().selectedItem, null);
  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "vault:generateTotp"),
    false,
  );
});

test("a verification that resolves after a newer prompt only runs the newer action", async () => {
  const { controller, mock, gates } = deferredVerifySetup();
  await controller.initialize();
  await controller.copyItemPassword("item-1");
  const first = controller.submitReprompt(MASTER);
  controller.cancelReprompt();
  await controller.fillItem("item-2");
  assert.equal(controller.getState().reprompt?.itemId, "item-2");
  gates[0]?.(true);
  await first;
  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "clipboard:copy"),
    false,
  );
  assert.equal(controller.getState().reprompt?.itemId, "item-2");

  const second = controller.submitReprompt(MASTER);
  gates[1]?.(true);
  await second;
  assert.equal(mock.calls.tabMessages.length, 1);
  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "clipboard:copy"),
    false,
  );
});

test("items without reprompt are filled and copied immediately", async () => {
  const { controller, calls } = await setup({ reprompt: null });
  await controller.fillItem("item-1");
  assert.equal(controller.getState().reprompt, null);
  assert.equal(calls.tabMessages.length, 1);
  await controller.copyItemPassword("item-1");
  assert.equal(typesOf(calls).includes("vault:verifyMasterPassword"), false);
  assert.equal(typesOf(calls).includes("clipboard:copy"), true);
});

test("over the desktop bridge a reprompt item is refused with a visible message", async () => {
  const { controller, calls } = await setup({ reprompt: 1, transport: "native" });
  await controller.fillItem("item-1");
  await controller.copyItemPassword("item-1");
  const state = controller.getState();
  assert.equal(state.reprompt, null);
  assert.equal(state.notice?.kind, "error");
  assert.ok(state.notice?.message.includes("master password"));
  assert.equal(calls.tabMessages.length, 0);
  assert.equal(typesOf(calls).includes("clipboard:copy"), false);
  assert.equal(typesOf(calls).includes("vault:verifyMasterPassword"), false);
});

test("editing an item through the form keeps URI match modes, custom field types, linked ids and the folder", async () => {
  const { controller, calls, item } = await setup({ reprompt: null });
  controller.openEditItem(item);

  const draft = createItemFormDraft(item, "editItem", "");
  draft.name = "Renamed";
  draft.urisText += "\nhttps://new.example.com";

  await controller.saveVaultItem(buildSaveVaultItemInput(draft, item, false));

  const update = calls.runtimeRequests.find(
    (r): r is Extract<RuntimeRequest, { type: "vault:updateItem" }> => r.type === "vault:updateItem",
  );
  assert.ok(update);
  assert.equal("folderId" in update.item, false);
  assert.deepEqual(update.item.login?.uris, [
    { uri: "https://github.com/login", matchType: 3 },
    { uri: "https://gist.github.com", matchType: 5 },
    { uri: "https://new.example.com", matchType: null },
  ]);
  assert.deepEqual(update.item.fields, [
    { name: "Flag", fieldType: "boolean", value: "true", linkedId: null },
    { name: "Linked user", fieldType: "linked", value: null, linkedId: 100 },
    { name: "Pin", fieldType: "hidden", value: "1234", linkedId: null },
  ]);

  const withSelector = buildSaveVaultItemInput(createItemFormDraft(item, "editItem", ""), item, true);
  assert.equal(withSelector.folderId, "folder-9");
  const created = buildSaveVaultItemInput(createItemFormDraft(null, "createLogin", ""), null, false);
  assert.equal(created.folderId, null);
});

test("an explicit folder choice is still sent and create keeps its null folder", async () => {
  const { controller, calls, item } = await setup({ reprompt: null });
  controller.openEditItem(item);
  await controller.saveVaultItem({
    mode: "edit",
    id: item.id,
    cipherType: "login",
    name: "Moved",
    username: null,
    password: null,
    totp: null,
    uris: [],
    notes: null,
    favorite: false,
    folderId: null,
    fields: [],
  });
  const update = calls.runtimeRequests.find(
    (r): r is Extract<RuntimeRequest, { type: "vault:updateItem" }> => r.type === "vault:updateItem",
  );
  assert.equal(update?.item.folderId, null);

  controller.openCreateItem("createLogin");
  await controller.saveVaultItem({
    mode: "create",
    cipherType: "login",
    name: "Fresh",
    username: null,
    password: null,
    totp: null,
    uris: [],
    notes: null,
    favorite: false,
    folderId: null,
    fields: [],
  });
  const create = calls.runtimeRequests.find(
    (r): r is Extract<RuntimeRequest, { type: "vault:createItem" }> => r.type === "vault:createItem",
  );
  assert.equal(create?.item.folderId, null);
});

test("item form drafts survive state updates and are dropped on cancel, save and reopen", async () => {
  const { controller, item } = await setup({ reprompt: null });
  controller.openEditItem(item);
  assert.equal(controller.getItemFormDraft(), null);

  const draft = {
    cipherType: "login" as const,
    name: "Half typed",
    username: "u",
    password: "typed-pw",
    totp: "",
    urisText: "",
    notes: "",
    favorite: false,
    folderId: null,
    fields: [],
  };
  controller.setItemFormDraft(draft);

  await controller.loadTotpForItem("item-1");
  await controller.tickTotp();
  assert.equal(controller.getItemFormDraft(), draft);

  const generated = await controller.generatePasswordValue();
  assert.equal(generated, "Generated-Password-99!");
  assert.equal(controller.getState().busyAction, null);
  assert.equal(controller.getItemFormDraft(), draft);

  controller.cancelItemForm();
  assert.equal(controller.getItemFormDraft(), null);

  controller.openEditItem(item);
  controller.setItemFormDraft(draft);
  controller.openEditItem(item);
  assert.equal(controller.getItemFormDraft(), null);
});

test("the one-second TOTP tick never re-renders an open form or reprompt", async () => {
  const { controller, item } = await setup({ reprompt: 1 });
  const before = controller.getState();
  await controller.loadTotpForItem("item-1");
  const afterTotp = controller.getState();
  assert.equal(isOnlyTotpChanged(before, afterTotp), true);
  assert.equal(shouldSkipTotpTickRender(afterTotp, false), false);
  assert.equal(shouldSkipTotpTickRender(afterTotp, true), true);

  controller.openEditItem(item);
  assert.equal(shouldSkipTotpTickRender(controller.getState(), false), true);
  controller.cancelItemForm();

  await controller.fillItem("item-1");
  assert.ok(controller.getState().reprompt);
  assert.equal(shouldSkipTotpTickRender(controller.getState(), false), true);
});

async function staleSummarySetup() {
  const stale = makeLogin("item-1", null);
  const current = makeLogin("item-1", 1);
  const mock = createMockPopupEnv({
    status: unlockedStatus(),
    activeTab: { id: 42, url: "https://github.com/login", title: "GitHub" },
    matches: [makeSummary(stale, true)],
    items: [current],
    onMessage: (req: RuntimeRequest) => {
      if (req.type === "vault:verifyMasterPassword") {
        return req.masterPassword === MASTER
          ? { ok: true, result: { verified: true } }
          : { ok: false, error: { code: "authFailed", message: "bad" } };
      }
      return undefined;
    },
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  return { controller, calls: mock.calls };
}

test("a stale summary does not release a fill for an item that now requires reprompt", async () => {
  const { controller, calls } = await staleSummarySetup();
  await controller.fillItem("item-1");
  assert.equal(calls.tabMessages.length, 0);
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
  await controller.submitReprompt(MASTER);
  assert.equal(calls.tabMessages.length, 1);
  assert.equal(controller.getState().reprompt, null);
});

test("a stale summary does not release a password copy for an item that now requires reprompt", async () => {
  const { controller, calls } = await staleSummarySetup();
  await controller.copyItemPassword("item-1");
  assert.equal(typesOf(calls).includes("clipboard:copy"), false);
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
  await controller.submitReprompt(MASTER);
  assert.equal(typesOf(calls).filter((t) => t === "clipboard:copy").length, 1);
});

test("a stale summary does not release a TOTP copy for an item that now requires reprompt", async () => {
  const { controller, calls } = await staleSummarySetup();
  await controller.copyItemTotp("item-1");
  assert.equal(typesOf(calls).includes("clipboard:copy"), false);
  assert.equal(controller.getState().reprompt?.itemId, "item-1");
  await controller.submitReprompt(MASTER);
  assert.equal(typesOf(calls).filter((t) => t === "clipboard:copy").length, 1);
});

