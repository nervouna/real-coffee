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
    totp: null,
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

function matchesByHost(req: { type: string; uri?: string }) {
  if (req.type !== "vault:listItemsForUri") {
    return undefined;
  }
  const host = new URL(req.uri ?? "about:blank").hostname;
  return {
    ok: true as const,
    result: { items: host === "github.com" ? [makeSummary(loginItem, true)] : [] },
  };
}

test("popup fill targets only frames matching the item and always passes frameId", async () => {
  const mock = createMockPopupEnv({
    status: unlocked,
    activeTab: { id: 9, url: "https://github.com/login", title: "GitHub" },
    items: [loginItem],
    matches: [makeSummary(loginItem, true)],
    frames: [
      { frameId: 7, parentFrameId: 0, url: "https://github.com/embedded" },
      { frameId: 3, parentFrameId: 0, url: "https://evil.example/login" },
      { frameId: 0, parentFrameId: -1, url: "https://github.com/login" },
      { frameId: 4, parentFrameId: 0, url: "about:blank" },
      { frameId: 5, parentFrameId: 0, url: "about:srcdoc" },
      { frameId: 6, parentFrameId: 0, url: "data:text/html,<form></form>" },
    ],
    onMessage: (req) => matchesByHost(req as { type: string; uri?: string }),
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  assert.deepEqual(
    mock.calls.tabMessages.map((entry) => [entry.tabId, entry.frameId]),
    [
      [9, 0],
      [9, 7],
    ],
  );
  assert.ok(mock.calls.tabMessages.every((entry) => entry.message.type === "content:fillCredentials"));
});

test("popup fill refuses to send when no frame matches the item", async () => {
  const mock = createMockPopupEnv({
    status: unlocked,
    activeTab: { id: 9, url: "https://github.com/login", title: "GitHub" },
    items: [loginItem],
    matches: [makeSummary(loginItem, true)],
    frames: [
      { frameId: 0, parentFrameId: -1, url: "https://evil.example/" },
      { frameId: 2, parentFrameId: 0, url: "https://other.example/" },
    ],
    onMessage: (req) => matchesByHost(req as { type: string; uri?: string }),
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.fillItem("login-1");

  assert.equal(mock.calls.tabMessages.length, 0);
  assert.equal(controller.getState().notice?.kind, "error");
});

test("popup clipboard copy of an item credential carries the item id", async () => {
  const mock = createMockPopupEnv({
    status: unlocked,
    items: [loginItem],
    matches: [makeSummary(loginItem, true)],
  });
  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.copyItemPassword("login-1");
  const copy = mock.calls.runtimeRequests.find((req) => req.type === "clipboard:copy");
  assert.ok(copy && copy.type === "clipboard:copy");
  assert.equal(copy.itemId, "login-1");
});
