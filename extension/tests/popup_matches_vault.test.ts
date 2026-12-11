import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { formatTotpCode, formatTotpCountdown } from "../src/popup/format.ts";
import type { VaultItem } from "../src/shared/types.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

const loginItem: VaultItem = {
  id: "login-1",
  organizationId: null,
  folderId: "folder-1",
  cipherType: "login",
  name: "GitHub",
  notes: "Main work account",
  favorite: true,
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

const plainNoteItem: VaultItem = {
  id: "note-plain-1",
  organizationId: null,
  folderId: null,
  cipherType: "secureNote",
  name: "SSH Recovery Instructions",
  notes: "Call IT desk if locked out",
  favorite: false,
  reprompt: null,
  fields: [],
  login: null,
  secureNote: { noteType: 0 },
  card: null,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

test("TOTP formatting and countdown helper compute 6-digit spacing and SVG ring progress", () => {
  assert.equal(formatTotpCode("123456"), "123 456");
  assert.equal(formatTotpCode("12345678"), "1234 5678");
  const countdown = formatTotpCountdown(15, 30);
  assert.equal(countdown.secondsLabel, "15s");
  assert.equal(countdown.ratio, 0.5);
});

test("tab matches load active tab items, fill credentials + auto-copy TOTP, and tick live TOTP", async () => {
  let totpRequests = 0;
  const mock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "wasm",
      nativeAvailable: false,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    preferences: { autoCopyTotp: true },
    activeTab: { id: 77, url: "https://github.com/login", title: "Sign in to GitHub" },
    items: [loginItem, plainNoteItem],
    matches: [makeSummary(loginItem, true)],
    onMessage: async (req) => {
      if (req.type === "vault:generateTotp") {
        totpRequests += 1;
        return {
          ok: true,
          result: {
            code: totpRequests === 1 ? "111222" : "333444",
            periodSeconds: 30,
            remainingSeconds: totpRequests === 1 ? 2 : 30,
          },
        };
      }
      return undefined;
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  const initialTotp = controller.getState().totpByItemId["login-1"];
  assert.equal(initialTotp?.code, "111222");
  assert.equal(initialTotp?.remainingSeconds, 2);

  await controller.tickTotp();
  assert.equal(controller.getState().totpByItemId["login-1"]?.remainingSeconds, 1);

  await controller.tickTotp();
  assert.equal(controller.getState().totpByItemId["login-1"]?.code, "333444");
  assert.equal(controller.getState().totpByItemId["login-1"]?.remainingSeconds, 30);

  await controller.fillItem("login-1");
  assert.equal(mock.calls.tabMessages.length, 1);
  assert.deepEqual(mock.calls.tabMessages[0], {
    tabId: 77,
    frameId: 0,
    message: {
      type: "content:fillCredentials",
      itemId: "login-1",
      username: "octocat",
      password: "gh-secret-password",
      totp: "333444",
    },
  });

  const copyReq = mock.calls.runtimeRequests.find(
    (r) => r.type === "clipboard:copy" && r.text === "333444",
  );
  assert.ok(copyReq);
  assert.equal(copyReq.type === "clipboard:copy" ? copyReq.isSensitive : false, true);

  await controller.copyItemPassword("login-1");
  const pwCopy = mock.calls.runtimeRequests.find(
    (r) => r.type === "clipboard:copy" && r.text === "gh-secret-password",
  );
  assert.ok(pwCopy);
});

test("vault search, type filter, and item CRUD", async () => {
  const mock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "native",
      nativeAvailable: true,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: true,
      lastSyncAt: null,
      version: "0.1.0",
    },
    items: [loginItem, plainNoteItem],
    foldersUnsupported: true,
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  assert.equal(controller.getState().foldersUnsupported, true);

  controller.setTypeFilter("secureNote");
  assert.equal(controller.getState().typeFilter, "secureNote");

  await controller.openItemDetail("note-plain-1");
  assert.equal(controller.getState().selectedItem?.name, "SSH Recovery Instructions");

  await controller.saveVaultItem({
    mode: "create",
    cipherType: "login",
    name: "Linear",
    username: "dev@example.com",
    password: "linear-password",
    totp: null,
    uris: ["https://linear.app"],
    notes: null,
    favorite: false,
    folderId: null,
    fields: [],
  });
  assert.equal(controller.getState().selectedItem?.name, "Linear");

  await controller.saveVaultItem({
    mode: "edit",
    id: controller.getState().selectedItem!.id,
    cipherType: "login",
    name: "Linear Work",
    username: "dev@example.com",
    password: "linear-password-2",
    totp: null,
    uris: ["https://linear.app"],
    notes: "Updated",
    favorite: true,
    folderId: null,
    fields: [],
  });
  assert.equal(controller.getState().selectedItem?.name, "Linear Work");
});

test("tab matches never list an API credential, even when the summary says domainMatched", async () => {
  const apiItem: VaultItem = { ...loginItem, id: "api-1", name: "GitHub API", isApiCredential: true };
  const mock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "wasm",
      nativeAvailable: false,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    activeTab: { id: 77, url: "https://github.com/login", title: "Sign in to GitHub" },
    items: [loginItem, apiItem],
    matches: [makeSummary(loginItem, true), makeSummary(apiItem, true)],
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  assert.deepEqual(
    controller.getState().matches.map((entry) => entry.id),
    ["login-1"],
  );
});
