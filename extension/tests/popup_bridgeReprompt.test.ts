import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { ClipboardService } from "../src/background/clipboard.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import { PopupController } from "../src/popup/controller.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";
import {
  FAKE_HOST_MASTER_PASSWORD,
  FakeNativeHostFactory,
  flushMicrotasks,
  type NativeFrame,
} from "./fakeNativeHost.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;
const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };
const PAGE_URL = "https://github.com/login";
const MASTER = FAKE_HOST_MASTER_PASSWORD;
const WRONG = "wrong-master-password";
const GUARDED_PASSWORD = "guarded-secret-password";

function login(id: string, reprompt: number | null, password: string, totp: string | null): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: `Item ${id}`,
    notes: `notes for ${id}`,
    favorite: false,
    reprompt,
    fields: [],
    login: { username: "octocat", password, totp, uris: [{ uri: PAGE_URL, matchType: null }] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

const lockedNativeStatus: VaultStatus = {
  status: "locked",
  transport: "native",
  nativeAvailable: true,
  email: null,
  baseUrl: null,
  canUnlockWithBiometrics: true,
  lastSyncAt: null,
  version: null,
};

async function bridgeSetup() {
  const hosts = new FakeNativeHostFactory({
    items: [login("guarded", 1, GUARDED_PASSWORD, "JBSWY3DPEHPK3PXP"), login("plain", null, "plain-pw", null)],
  });
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  await settingsStore.save({ transportPreference: "native" });
  const alarms = new MockAlarms();
  const copies: string[] = [];
  const router = new VaultRouter({
    nativeClient: new NativeClient({ connectNative: hosts.connect }),
    standaloneVault: { lock: async () => ({ status: "signedOut" }) } as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms,
    clipboard: new ClipboardService({
      alarms,
      settingsStore,
      writeClipboard: async (text) => {
        copies.push(text);
      },
      clearClipboard: async () => {},
    }),
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: PAGE_URL }],
    getActiveTabId: async () => 42,
  });
  const mock = createMockPopupEnv({
    status: lockedNativeStatus,
    activeTab: { id: 42, url: PAGE_URL, title: "GitHub" },
    onMessage: (req: RuntimeRequest) => router.handleRuntimeMessage(req, popupSender),
  });
  const controller = new PopupController(mock.env);
  const states: string[] = [];
  controller.subscribe((state) => {
    states.push(JSON.stringify(state));
  });
  await controller.initialize();
  assert.equal(controller.getState().status?.status, "unlocked");
  return { controller, hosts, mock, copies, states };
}

function framesCarrying(frames: NativeFrame[], secret: string): NativeFrame[] {
  return frames.filter((frame) => JSON.stringify(frame).includes(secret));
}

function itemFetches(frames: NativeFrame[]): NativeFrame[] {
  return frames.filter(
    (frame) => frame.method === "getItem" || frame.method === "getItemWithMasterPassword",
  );
}

function assertNoStateHolds(states: string[], ...secrets: string[]): void {
  for (const state of states) {
    for (const secret of secrets) {
      assert.equal(state.includes(secret), false);
    }
  }
}

test("over the desktop bridge a reprompt fill sends the master password in one request and the next fill asks again", async () => {
  const { controller, hosts, mock, states } = await bridgeSetup();

  await controller.fillItem("guarded");
  assert.equal(controller.getState().reprompt?.itemId, "guarded");
  assert.equal(controller.getState().notice, null);
  assert.equal(itemFetches(hosts.frames).length, 0);

  await controller.submitReprompt(WRONG);
  assert.equal(controller.getState().reprompt?.busy, false);
  assert.ok(controller.getState().reprompt?.error);
  assert.equal(mock.calls.tabMessages.length, 0);
  assert.deepEqual(
    framesCarrying(hosts.frames, WRONG).map((frame) => frame.method),
    ["getItemWithMasterPassword"],
  );

  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.equal(mock.calls.tabMessages.length, 1);
  const fill = mock.calls.tabMessages[0]?.message as { password?: string; totp?: string };
  assert.equal(fill.password, GUARDED_PASSWORD);
  assert.equal(fill.totp, "654321");
  assert.deepEqual(
    framesCarrying(hosts.frames, MASTER).map((frame) => frame.method),
    ["getItemWithMasterPassword"],
  );

  const fetchesBefore = itemFetches(hosts.frames).length;
  await controller.fillItem("guarded");
  assert.equal(controller.getState().reprompt?.itemId, "guarded");
  assert.equal(itemFetches(hosts.frames).length, fetchesBefore);
  assert.equal(mock.calls.tabMessages.length, 1);
  assert.equal(framesCarrying(hosts.frames, MASTER).length, 1);
  assertNoStateHolds(states, MASTER, WRONG);
});

test("over the desktop bridge password and TOTP copies of a reprompt item each need the master password", async () => {
  const { controller, hosts, copies, states } = await bridgeSetup();

  await controller.copyItemPassword("guarded");
  assert.ok(controller.getState().reprompt);
  assert.deepEqual(copies, []);
  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.deepEqual(copies, [GUARDED_PASSWORD]);

  await controller.copyItemTotp("guarded");
  assert.equal(controller.getState().reprompt?.itemId, "guarded");
  assert.deepEqual(copies, [GUARDED_PASSWORD]);
  await controller.submitReprompt(MASTER);
  assert.deepEqual(copies, [GUARDED_PASSWORD, "654321"]);

  assert.deepEqual(
    framesCarrying(hosts.frames, MASTER).map((frame) => frame.method),
    ["getItemWithMasterPassword", "getItemWithMasterPassword"],
  );
  assert.equal(
    hosts.frames.some((frame) => frame.method === "verifyMasterPassword"),
    false,
  );
  assertNoStateHolds(states, MASTER);
});

test("over the desktop bridge a reprompt item detail opens after the bar, its secrets copy without asking and reopening asks again", async () => {
  const { controller, hosts, copies, states } = await bridgeSetup();

  await controller.openItemDetail("guarded");
  assert.equal(controller.getState().selectedItem, null);
  await controller.submitReprompt(MASTER);
  const selected = controller.getState().selectedItem;
  assert.equal(selected?.id, "guarded");
  assert.equal(selected?.login?.password, GUARDED_PASSWORD);
  assert.equal(controller.getState().totpByItemId.guarded?.code, "123456");

  await controller.copySelectedItemSecret(GUARDED_PASSWORD, "password", true);
  assert.equal(controller.getState().reprompt, null);
  assert.deepEqual(copies, [GUARDED_PASSWORD]);

  await controller.tickTotp();
  controller.closeItemDetail();
  await controller.refreshMatches();
  await controller.loadTotpForItem("guarded");

  await controller.openItemDetail("guarded");
  assert.equal(controller.getState().reprompt?.itemId, "guarded");

  assert.equal(framesCarrying(hosts.frames, MASTER).length, 1);
  assert.equal(
    hosts.frames.some(
      (frame) =>
        frame.method === "generateTotp" &&
        (frame.params?.itemId === "guarded" || frame.params?.id === "guarded"),
    ),
    false,
  );
  assert.equal(
    hosts.frames.some((frame) => frame.method === "getItem" && frame.params?.id === "guarded"),
    false,
  );
  assertNoStateHolds(states, MASTER);
});

test("over the desktop bridge saving an edited reprompt item asks for the master password and shows the saved item", async () => {
  const { controller, hosts, states } = await bridgeSetup();
  await controller.openItemDetail("guarded");
  await controller.submitReprompt(MASTER);
  const selected = controller.getState().selectedItem;
  assert.ok(selected);
  controller.openEditItem(selected);

  await controller.saveVaultItem({
    mode: "edit",
    id: "guarded",
    cipherType: "login",
    name: "Renamed",
    username: "octocat",
    password: GUARDED_PASSWORD,
    totp: "JBSWY3DPEHPK3PXP",
    uris: [PAGE_URL],
    notes: null,
    favorite: false,
    fields: [],
  });
  assert.equal(controller.getState().reprompt?.itemId, "guarded");
  assert.equal(controller.getState().notice, null);

  await controller.submitReprompt(WRONG);
  assert.ok(controller.getState().reprompt?.error);
  assert.equal(hosts.config.items?.find((item) => item.id === "guarded")?.name, "Item guarded");

  const fetchesBefore = itemFetches(hosts.frames).length;
  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.equal(controller.getState().notice?.kind, "success");
  assert.equal(hosts.config.items?.find((item) => item.id === "guarded")?.name, "Renamed");
  assert.equal(controller.getState().selectedItem?.name, "Renamed");
  assert.equal(controller.getState().selectedItem?.login?.password, GUARDED_PASSWORD);
  assert.equal(itemFetches(hosts.frames).length, fetchesBefore);
  assert.deepEqual(
    framesCarrying(hosts.frames, MASTER).map((frame) => frame.method),
    ["getItemWithMasterPassword", "updateItem"],
  );
  assertNoStateHolds(states, MASTER, WRONG);
});

test("over the desktop bridge a lock before the master password arrives drops the bar without releasing anything", async () => {
  const { controller, hosts, mock, copies } = await bridgeSetup();
  await controller.fillItem("guarded");
  hosts.current.pushLocked();
  await controller.submitReprompt(MASTER);
  assert.equal(controller.getState().reprompt, null);
  assert.equal(controller.getState().status?.status, "locked");
  assert.equal(mock.calls.tabMessages.length, 0);
  assert.deepEqual(copies, []);
});

test("over the desktop bridge a release that resolves after the bar is cancelled performs nothing", async () => {
  const { controller, hosts, mock } = await bridgeSetup();
  await controller.fillItem("guarded");
  const host = hosts.current;
  host.holdResponses = true;
  const pending = controller.submitReprompt(MASTER);
  await flushMicrotasks();
  controller.cancelReprompt();
  const held = host.held.find((frame) => frame.method === "getItemWithMasterPassword");
  assert.ok(held);
  host.respond(held, structuredClone(hosts.config.items?.find((item) => item.id === "guarded")));
  await pending;
  assert.equal(controller.getState().reprompt, null);
  assert.equal(mock.calls.tabMessages.length, 0);
});

test("over the desktop bridge items without reprompt fill without the bar", async () => {
  const { controller, hosts, mock } = await bridgeSetup();
  await controller.fillItem("plain");
  assert.equal(controller.getState().reprompt, null);
  assert.equal(mock.calls.tabMessages.length, 1);
  assert.equal(framesCarrying(hosts.frames, MASTER).length, 0);
});
