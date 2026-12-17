import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import type { VaultItem } from "../src/shared/types.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

const loginItem: VaultItem = {
  id: "login-1",
  organizationId: null,
  folderId: null,
  cipherType: "login",
  name: "GitHub",
  notes: null,
  favorite: false,
  reprompt: null,
  fields: [],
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

const twoFrames = [
  { frameId: 0, parentFrameId: -1, url: "https://github.com/login" },
  { frameId: 7, parentFrameId: 0, url: "https://github.com/embedded" },
];

function build(
  fillAnswer: (frameId: number) => { ok: boolean; filled: boolean } | null,
  autoCopyTotp: boolean,
) {
  return createMockPopupEnv({
    status: unlocked,
    preferences: { autoCopyTotp },
    activeTab: { id: 9, url: "https://github.com/login", title: "GitHub" },
    items: [loginItem],
    matches: [makeSummary(loginItem, true)],
    frames: twoFrames,
    fillAnswer,
    onMessage: (req) => {
      if (req.type === "vault:listItemsForUri") {
        return { ok: true, result: { items: [makeSummary(loginItem, true)] } };
      }
      return undefined;
    },
  });
}

test("popup fill reports success when one frame filled a field", async () => {
  const mock = build((frameId) => ({ ok: true, filled: frameId === 7 }), false);
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  assert.equal(mock.calls.tabMessages.length, 2);
  assert.deepEqual(controller.getState().notice, { kind: "success", message: "Filled GitHub" });
  assert.equal(controller.getState().busyAction, null);
});

test("popup fill reports nothing filled when no frame filled a field", async () => {
  const mock = build(() => ({ ok: true, filled: false }), false);
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  assert.equal(mock.calls.tabMessages.length, 2);
  assert.deepEqual(controller.getState().notice, {
    kind: "error",
    message: "No field on this page could be filled",
  });
  assert.equal(controller.getState().busyAction, null);
});

test("popup fill treats a missing answer as nothing filled", async () => {
  const mock = build(() => null, false);
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  assert.equal(controller.getState().notice?.kind, "error");
});

test("popup fill still copies the TOTP and says so when nothing was filled", async () => {
  const mock = build(() => ({ ok: true, filled: false }), true);
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  const copies = mock.calls.runtimeRequests.filter((req) => req.type === "clipboard:copy");
  assert.equal(copies.length, 1);
  assert.deepEqual(controller.getState().notice, {
    kind: "error",
    message: "No field on this page could be filled; TOTP copied",
  });
});

test("popup fill copies the TOTP and reports success when a field was filled", async () => {
  const mock = build(() => ({ ok: true, filled: true }), true);
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  const copies = mock.calls.runtimeRequests.filter((req) => req.type === "clipboard:copy");
  assert.equal(copies.length, 1);
  assert.deepEqual(controller.getState().notice, {
    kind: "success",
    message: "Filled GitHub and copied TOTP",
  });
});
