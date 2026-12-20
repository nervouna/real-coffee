import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { ClipboardService } from "../src/background/clipboard.ts";
import { PENDING_CAPTURE_TTL_MS, VaultRouter } from "../src/background/vaultRouter.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import {
  VaultError,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";
import { FakeNativeHostFactory, flushMicrotasks, unavailableNativeHost } from "./fakeNativeHost.ts";
import type { ConnectNativeFn } from "../src/bridge/nativeClient.ts";

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;
const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };
const PAGE_URL = "https://github.com/login";

function contentSender(url = PAGE_URL, frameId = 0, tabId = 5) {
  return { id: EXT_ID, url, origin: new URL(url).origin, frameId, tab: { id: tabId } };
}

function makeItem(id: string, reprompt: number | null): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: `Item ${id}`,
    notes: null,
    favorite: false,
    reprompt,
    fields: [],
    login: {
      username: "octocat",
      password: "gh-secret-password",
      totp: null,
      uris: [{ uri: PAGE_URL, matchType: null }],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

function summarize(item: VaultItem): VaultItemSummary {
  return {
    id: item.id,
    name: item.name,
    cipherType: item.cipherType,
    folderId: item.folderId,
    favorite: item.favorite,
    reprompt: item.reprompt,
    username: item.login?.username ?? null,
    subtitle: null,
    uris: item.login?.uris ?? [],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["domainContext"],
  };
}

function unlockedStatus(): VaultStatus {
  return {
    status: "unlocked",
    transport: "wasm",
    nativeAvailable: false,
    email: "alice@example.com",
    baseUrl: "https://vault.example.test",
    canUnlockWithBiometrics: false,
    lastSyncAt: null,
    version: "0.1.0",
  };
}

async function makeRouter(
  options: {
    transport?: "wasm" | "native";
    nowRef?: { ms: number };
    connectNative?: ConnectNativeFn;
    status?: { current: VaultStatus };
  } = {},
) {
  const localStorage = new MemoryStorageArea();
  const settingsStore = new SettingsStore(localStorage);
  await settingsStore.save({
    transportPreference: options.transport ?? "wasm",
    lockTimeoutMinutes: 10,
  });
  const alarms = new MockAlarms();
  const items = new Map<string, VaultItem>([
    ["plain", makeItem("plain", null)],
    ["locked-down", makeItem("locked-down", 1)],
    ["stale-summary", makeItem("stale-summary", 1)],
  ]);
  const verified: string[] = [];
  const nowRef = options.nowRef ?? { ms: 1_000_000 };
  const standaloneLocks: number[] = [];
  const standalone = {
    getStatus: async () => (options.status ? options.status.current : unlockedStatus()),
    listItemsForUri: async () =>
      Array.from(items.values()).map((item) =>
        summarize(item.id === "stale-summary" ? { ...item, reprompt: null } : item),
      ),
    getItem: async (id: string) => structuredClone(items.get(id)!),
    generateTotp: async () => ({ code: "123456", periodSeconds: 30, remainingSeconds: 10 }),
    listPasskeysForRp: async () => [],
    updateItem: async (patch: { id: string }) => structuredClone(items.get(patch.id)!),
    verifyMasterPassword: async (password: string) => {
      verified.push(password);
      if (password !== "correct-master-password") {
        throw new VaultError("authFailed", "Invalid master password", [password]);
      }
    },
    lock: async () => {
      standaloneLocks.push(nowRef.ms);
      return { ...unlockedStatus(), status: "locked" as const };
    },
    signIn: async () => {
      if (options.status) {
        options.status.current = unlockedStatus();
      }
      return { status: "unlocked" as const };
    },
    signOut: async () => ({ ...unlockedStatus(), status: "signedOut" as const }),
  } as unknown as StandaloneVault;
  const nativeClient = new NativeClient({
    connectNative: options.connectNative ?? unavailableNativeHost(),
  });
  const router = new VaultRouter({
    nativeClient,
    standaloneVault: standalone,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms,
    clipboard: new ClipboardService({
      alarms,
      settingsStore,
      writeClipboard: async () => {},
      clearClipboard: async () => {},
    }),
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
    now: () => nowRef.ms,
  });
  return { router, alarms, verified, nowRef, standaloneLocks, settingsStore };
}

function idleAlarms(alarms: MockAlarms): number {
  return alarms.created.filter((a) => a.name === "rc.idle-lock").length;
}

test("content-script status, list, settings and plain getItem calls never reset the idle timer", async () => {
  const { router, alarms } = await makeRouter();
  const page = contentSender();

  const calls: RuntimeRequest[] = [
    { type: "vault:getStatus" },
    { type: "vault:getSettings" },
    { type: "vault:listItemsForUri", uri: PAGE_URL },
    { type: "vault:getItem", id: "plain" },
    { type: "vault:getItem", id: "plain", recordUsage: true },
    { type: "vault:generateTotp", itemId: "plain" },
    { type: "vault:listPasskeysForRp", rpId: "github.com" },
  ];
  for (const call of calls) {
    const res = await router.handleRuntimeMessage(call, page);
    assert.equal(res.ok, true, call.type);
  }
  assert.equal(idleAlarms(alarms), 0);
});

test("a trusted user fill action from a content script resets the idle timer", async () => {
  const { router, alarms } = await makeRouter();
  const res = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "plain", recordUsage: true, userInitiated: true },
    contentSender(),
  );
  assert.equal(res.ok, true);
  assert.equal(idleAlarms(alarms), 1);
  assert.ok(alarms.created.some((a) => a.name === "rc.idle-lock" && a.delayInMinutes === 10));

  const failing = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "missing", userInitiated: true },
    contentSender(),
  );
  assert.equal(failing.ok, false);
  assert.equal(idleAlarms(alarms), 1);
});

test("extension-page activity resets the idle timer, lock and sign-out do not", async () => {
  const { router, alarms } = await makeRouter();
  await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  await router.handleRuntimeMessage(
    { type: "vault:listItemsForUri", uri: PAGE_URL },
    popupSender,
  );
  assert.equal(idleAlarms(alarms), 2);

  await router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
  await router.handleRuntimeMessage({ type: "vault:signOut" }, popupSender);
  assert.equal(idleAlarms(alarms), 2);
  assert.ok(alarms.cleared.includes("rc.idle-lock"));
});

test("a content script cannot spoof extension-page activity", async () => {
  const { router, alarms } = await makeRouter();
  const res = await router.handleRuntimeMessage({ type: "vault:touchActivity" }, contentSender());
  assert.equal(res.ok, false);
  assert.equal(idleAlarms(alarms), 0);
});

test("content unlockWithBiometrics on an already unlocked vault does not reset the idle timer", async () => {
  const { router, alarms } = await makeRouter();
  const res = await router.handleRuntimeMessage(
    { type: "vault:unlockWithBiometrics" },
    contentSender(),
  );
  assert.equal(res.ok, true);
  assert.equal(idleAlarms(alarms), 0);
});

test("content getItem, generateTotp and updateItem refuse reprompt items", async () => {
  const { router } = await makeRouter();
  const page = contentSender();

  const get = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "locked-down", recordUsage: true, userInitiated: true },
    page,
  );
  assert.equal(get.ok, false);
  if (!get.ok) {
    assert.equal(get.error.code, "repromptRequired");
    assert.equal(JSON.stringify(get).includes("gh-secret-password"), false);
  }

  const totp = await router.handleRuntimeMessage(
    { type: "vault:generateTotp", itemId: "locked-down" },
    page,
  );
  assert.equal(totp.ok, false);
  if (!totp.ok) {
    assert.equal(totp.error.code, "repromptRequired");
  }

  const update = await router.handleRuntimeMessage(
    { type: "vault:updateItem", item: { id: "locked-down", login: { password: "x" } } },
    page,
  );
  assert.equal(update.ok, false);
  if (!update.ok) {
    assert.equal(update.error.code, "repromptRequired");
  }

  const stale = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "stale-summary" },
    page,
  );
  assert.equal(stale.ok, false);
  if (!stale.ok) {
    assert.equal(stale.error.code, "repromptRequired");
  }

  const plain = await router.handleRuntimeMessage({ type: "vault:getItem", id: "plain" }, page);
  assert.equal(plain.ok, true);
});

test("verifyMasterPassword is extension-page only and checks the master password in standalone mode", async () => {
  const { router, verified } = await makeRouter();

  const fromPage = await router.handleRuntimeMessage(
    { type: "vault:verifyMasterPassword", masterPassword: "correct-master-password" },
    contentSender(),
  );
  assert.equal(fromPage.ok, false);
  assert.deepEqual(verified, []);

  const wrong = await router.handleRuntimeMessage(
    { type: "vault:verifyMasterPassword", masterPassword: "wrong-master-password" },
    popupSender,
  );
  assert.equal(wrong.ok, false);
  if (!wrong.ok) {
    assert.equal(wrong.error.code, "authFailed");
    assert.equal(wrong.error.message.includes("wrong-master-password"), false);
  }

  const right = await router.handleRuntimeMessage(
    { type: "vault:verifyMasterPassword", masterPassword: "correct-master-password" },
    popupSender,
  );
  assert.equal(right.ok, true);
  if (right.ok) {
    assert.deepEqual(right.result, { verified: true });
  }
});

test("verifyMasterPassword over the desktop bridge asks the host and never the standalone vault", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("locked-down", 1)] });
  const { router, verified } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);

  const wrong = await router.handleRuntimeMessage(
    { type: "vault:verifyMasterPassword", masterPassword: "wrong-master-password" },
    popupSender,
  );
  assert.equal(wrong.ok, false);
  if (!wrong.ok) {
    assert.equal(wrong.error.code, "authFailed");
    assert.equal(wrong.error.message.includes("wrong-master-password"), false);
  }

  const right = await router.handleRuntimeMessage(
    { type: "vault:verifyMasterPassword", masterPassword: "correct-master-password" },
    popupSender,
  );
  assert.equal(right.ok, true);
  if (right.ok) {
    assert.deepEqual(right.result, { verified: true });
  }
  assert.deepEqual(
    hosts.frames.filter((frame) => frame.method === "verifyMasterPassword").length,
    2,
  );
  assert.deepEqual(verified, []);
});

test("extension-page reads with a master password verify it first in standalone mode", async () => {
  const { router, verified } = await makeRouter();

  const wrong = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "locked-down", masterPassword: "wrong-master-password" },
    popupSender,
  );
  assert.equal(wrong.ok, false);
  if (!wrong.ok) {
    assert.equal(wrong.error.code, "authFailed");
    assert.equal(JSON.stringify(wrong).includes("gh-secret-password"), false);
  }

  const right = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "locked-down", masterPassword: "correct-master-password" },
    popupSender,
  );
  assert.equal(right.ok, true);
  const totp = await router.handleRuntimeMessage(
    { type: "vault:generateTotp", itemId: "locked-down", masterPassword: "wrong-master-password" },
    popupSender,
  );
  assert.equal(totp.ok, false);
  const update = await router.handleRuntimeMessage(
    {
      type: "vault:updateItem",
      item: { id: "locked-down", reprompt: 0 },
      masterPassword: "wrong-master-password",
    },
    popupSender,
  );
  assert.equal(update.ok, false);
  assert.deepEqual(verified, [
    "wrong-master-password",
    "correct-master-password",
    "wrong-master-password",
    "wrong-master-password",
  ]);
});

test("page frames cannot send a master password with item requests", async () => {
  const { router, verified } = await makeRouter();
  const page = contentSender();
  const requests: RuntimeRequest[] = [
    { type: "vault:getItem", id: "plain", masterPassword: "correct-master-password" },
    { type: "vault:generateTotp", itemId: "plain", masterPassword: "correct-master-password" },
    {
      type: "vault:updateItem",
      item: { id: "plain", login: { password: "x" } },
      masterPassword: "correct-master-password",
    },
  ];
  for (const request of requests) {
    const res = await router.handleRuntimeMessage(request, page);
    assert.equal(res.ok, false, request.type);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden", request.type);
    }
  }
  assert.deepEqual(verified, []);
});

test("pending login captures survive navigation only for the same tab, frame and origin and expire", async () => {
  const { router, nowRef } = await makeRouter();
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };

  const stash = await router.handleRuntimeMessage(
    { type: "vault:stashCapture", capture },
    contentSender(),
  );
  assert.equal(stash.ok, true);

  const otherOrigin = await router.handleRuntimeMessage(
    { type: "vault:takeCapture" },
    contentSender("https://evil.example/landing"),
  );
  assert.equal(otherOrigin.ok && otherOrigin.result.capture, null);

  const otherTab = await router.handleRuntimeMessage(
    { type: "vault:takeCapture" },
    contentSender(PAGE_URL, 0, 9),
  );
  assert.equal(otherTab.ok && otherTab.result.capture, null);

  const otherFrame = await router.handleRuntimeMessage(
    { type: "vault:takeCapture" },
    contentSender(PAGE_URL, 3),
  );
  assert.equal(otherFrame.ok && otherFrame.result.capture, null);

  const taken = await router.handleRuntimeMessage(
    { type: "vault:takeCapture" },
    contentSender("https://github.com/home"),
  );
  assert.equal(taken.ok, true);
  if (taken.ok) {
    assert.deepEqual(taken.result.capture, { origin: "https://github.com", ...capture });
  }

  const again = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
  assert.equal(again.ok && again.result.capture, null);

  await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
  nowRef.ms += PENDING_CAPTURE_TTL_MS + 1;
  const expired = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
  assert.equal(expired.ok && expired.result.capture, null);

  await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
  await router.handleRuntimeMessage({ type: "vault:discardCapture" }, contentSender());
  const discarded = await router.handleRuntimeMessage(
    { type: "vault:takeCapture" },
    contentSender(),
  );
  assert.equal(discarded.ok && discarded.result.capture, null);

  const fromPopup = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, popupSender);
  assert.equal(fromPopup.ok, false);
});

test("pending captures are dropped on lock, sign-out and the idle alarm", async () => {
  const { router } = await makeRouter();
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };
  const events: Array<() => Promise<unknown>> = [
    () => router.handleRuntimeMessage({ type: "vault:lock" }, popupSender),
    () => router.handleRuntimeMessage({ type: "vault:signOut" }, popupSender),
    () => router.handleAlarm("rc.idle-lock"),
  ];
  for (const event of events) {
    await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
    await event();
    const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
    assert.equal(taken.ok && taken.result.capture, null);
  }
});

test("standalone: a capture from the signed-in server's origin is refused and never kept", async () => {
  const status = { current: unlockedStatus() };
  const { router } = await makeRouter({ status });
  const capture = { title: "Vaultwarden", username: "", password: "master-password-canary" };
  const server = contentSender("https://vault.example.test/#/lock");

  const policy = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, server);
  assert.equal(policy.ok && policy.result.allowed, false);
  const refused = await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, server);
  assert.equal(refused.ok, false);
  if (!refused.ok) {
    assert.equal(refused.error.code, "forbidden");
    assert.ok(!JSON.stringify(refused.error).includes(capture.password));
  }
  const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, server);
  assert.equal(taken.ok && taken.result.capture, null);

  const elsewhere = contentSender();
  const allowed = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, elsewhere);
  assert.equal(allowed.ok && allowed.result.allowed, true);
  const stashed = await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, elsewhere);
  assert.equal(stashed.ok, true);
});

for (const refusedStatus of ["locked", "unlocked"] as const) {
  test(`standalone: a capture is refused when the status is ${refusedStatus} with no server url`, async () => {
    const status: { current: VaultStatus } = {
      current: { ...unlockedStatus(), status: refusedStatus, baseUrl: null },
    };
    const { router } = await makeRouter({ status });
    const capture = { title: "Login", username: "octocat", password: "captured-secret" };

    const refused = await router.handleRuntimeMessage(
      { type: "vault:stashCapture", capture },
      contentSender(),
    );
    assert.equal(refused.ok, false);
    if (!refused.ok) {
      assert.equal(refused.error.code, "forbidden");
    }
    const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
    assert.equal(taken.ok && taken.result.capture, null);
  });
}

test("standalone: a capture is accepted when the status is signedOut with no server url", async () => {
  const status: { current: VaultStatus } = {
    current: { ...unlockedStatus(), status: "signedOut", email: null, baseUrl: null },
  };
  const { router } = await makeRouter({ status });
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };

  const stashed = await router.handleRuntimeMessage(
    { type: "vault:stashCapture", capture },
    contentSender(),
  );
  assert.equal(stashed.ok, true);
});

test("standalone: a capture kept while signed out is dropped once that origin becomes the signed-in server", async () => {
  const status: { current: VaultStatus } = {
    current: { ...unlockedStatus(), status: "signedOut", email: null, baseUrl: null },
  };
  const { router } = await makeRouter({ status });
  const capture = { title: "Vaultwarden", username: "", password: "master-password-canary" };
  const server = contentSender("https://vault.example.test/#/login");

  const stashed = await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, server);
  assert.equal(stashed.ok, true);
  status.current = unlockedStatus();
  const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, server);
  assert.equal(taken.ok && taken.result.capture, null);
});

test("standalone: captures are refused while the server origin cannot be read", async () => {
  const status = { current: { ...unlockedStatus(), baseUrl: "not a url" } };
  const { router } = await makeRouter({ status });
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };

  const policy = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, contentSender());
  assert.equal(policy.ok && policy.result.allowed, false);
  const refused = await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
  assert.equal(refused.ok, false);
});

test("in desktop bridge mode no idle-lock alarm exists after unlock and activity, and a stale one is cleared", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  await router.handleRuntimeMessage(
    { type: "vault:unlockWithPassword", masterPassword: "correct-master-password" },
    popupSender,
  );
  assert.equal(idleAlarms(alarms), 0);
  assert.ok(alarms.cleared.includes("rc.idle-lock"));
});

test("switching the transport moves the idle-lock alarm in both directions", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(idleAlarms(alarms), 0);

  await router.updateSettings({ transportPreference: "wasm" });
  assert.equal(idleAlarms(alarms), 1);
  assert.ok(alarms.created.some((a) => a.name === "rc.idle-lock" && a.delayInMinutes === 10));

  const clearedBefore = alarms.cleared.filter((n) => n === "rc.idle-lock").length;
  await router.updateSettings({ transportPreference: "native" });
  assert.equal(idleAlarms(alarms), 1);
  assert.equal(alarms.cleared.filter((n) => n === "rc.idle-lock").length, clearedBefore + 1);

  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(idleAlarms(alarms), 1);

  await router.updateSettings({ transportPreference: "wasm" });
  assert.equal(idleAlarms(alarms), 2);
});

test("auto transport with the desktop app reachable schedules no idle-lock alarm", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms } = await makeRouter({ transport: "wasm", connectNative: hosts.connect });
  await router.updateSettings({ transportPreference: "auto" });
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(idleAlarms(alarms), 0);
});

test("a lock pushed by the host clears pending captures in bridge mode and schedules no idle-lock alarm", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };

  await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
  const kept = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
  assert.equal(kept.ok && kept.result.capture?.password, capture.password);

  await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());
  hosts.current.pushLocked();
  await flushMicrotasks();
  const dropped = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
  assert.equal(dropped.ok && dropped.result.capture, null);
  assert.equal(idleAlarms(alarms), 0);
});

test("switching the preference to Desktop Bridge locks an unlocked standalone vault", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(idleAlarms(alarms), 1);

  await router.handleRuntimeMessage(
    { type: "vault:updateSettings", settings: { transportPreference: "native" } },
    popupSender,
  );
  assert.equal(standaloneLocks.length, 1);
  assert.equal(idleAlarms(alarms), 1);
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
});

test("a second switch to Desktop Bridge after a standalone unlock locks the standalone vault again", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const status = { current: unlockedStatus() };
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect, status });
  const switchTo = (transportPreference: "wasm" | "native") =>
    router.handleRuntimeMessage(
      { type: "vault:updateSettings", settings: { transportPreference } },
      popupSender,
    );

  await switchTo("native");
  assert.equal(standaloneLocks.length, 1);
  assert.equal(idleAlarms(alarms), 0);
  status.current = { ...unlockedStatus(), status: "locked" };

  await switchTo("wasm");
  const signIn = await router.handleRuntimeMessage(
    {
      type: "vault:signIn",
      baseUrl: "https://vault.example.test",
      email: "alice@example.com",
      masterPassword: "correct-master-password",
    },
    popupSender,
  );
  assert.equal(signIn.ok, true);
  assert.equal(status.current.status, "unlocked");
  const alarmsBefore = idleAlarms(alarms);
  assert.ok(alarmsBefore > 0);

  await switchTo("native");
  assert.equal(standaloneLocks.length, 2);
  assert.equal(idleAlarms(alarms), alarmsBefore);
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
});

test("under auto, a second move of the route to the desktop after a standalone unlock locks the standalone vault again", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  hosts.available = false;
  const status = { current: unlockedStatus() };
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect, status });
  await router.updateSettings({ transportPreference: "auto" });
  assert.equal(standaloneLocks.length, 0);

  hosts.available = true;
  const first = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(first.ok && first.result.transport, "native");
  assert.equal(standaloneLocks.length, 1);
  status.current = { ...unlockedStatus(), status: "locked" };

  hosts.available = false;
  hosts.current.port.exit();
  await flushMicrotasks();
  const signIn = await router.handleRuntimeMessage(
    {
      type: "vault:signIn",
      baseUrl: "https://vault.example.test",
      email: "alice@example.com",
      masterPassword: "correct-master-password",
    },
    popupSender,
  );
  assert.equal(signIn.ok, true);
  assert.equal(status.current.status, "unlocked");
  const alarmsBefore = idleAlarms(alarms);
  assert.ok(alarmsBefore > 1);

  hosts.available = true;
  const second = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(second.ok && second.result.transport, "native");
  assert.equal(standaloneLocks.length, 2);
  assert.equal(idleAlarms(alarms), alarmsBefore);
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
});

test("switching to auto forgets the standalone route, so a reachable desktop takes the idle lock", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(idleAlarms(alarms), 1);

  await router.updateSettings({ transportPreference: "auto" });
  assert.equal(idleAlarms(alarms), 1);
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
  assert.equal(standaloneLocks.length, 1);
});

test("under auto, the standalone vault is locked once when the route moves to the desktop", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  hosts.available = false;
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.updateSettings({ transportPreference: "auto" });
  assert.equal(idleAlarms(alarms), 1);
  assert.equal(standaloneLocks.length, 0);

  hosts.available = true;
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok && status.result.transport, "native");
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
  assert.equal(standaloneLocks.length, 1);

  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(standaloneLocks.length, 1);
  assert.equal(idleAlarms(alarms), 1);
});

test("under auto, a lock on the desktop route also locks the standalone vault", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  hosts.available = false;
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.updateSettings({ transportPreference: "auto" });
  assert.equal(idleAlarms(alarms), 1);

  hosts.available = true;
  const res = await router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
  assert.equal(res.ok && res.result.transport, "native");
  assert.equal(alarms.cleared.at(-1), "rc.idle-lock");
  assert.equal(standaloneLocks.length, 1);
});

test("under auto, a standalone sign-in after a desktop route keeps its own idle-lock alarm", async () => {
  const hosts = new FakeNativeHostFactory({ initialStatus: "signedOut" });
  const status = { current: { ...unlockedStatus(), status: "signedOut" as const } };
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect, status });
  await router.updateSettings({ transportPreference: "auto" });
  const before = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(before.ok && before.result.transport, "native");
  assert.equal(idleAlarms(alarms), 0);
  const locksBefore = standaloneLocks.length;
  const clearsBefore = alarms.cleared.length;

  const signIn = await router.handleRuntimeMessage(
    {
      type: "vault:signIn",
      baseUrl: "https://vault.example.test",
      email: "alice@example.com",
      masterPassword: "correct-master-password",
    },
    popupSender,
  );
  assert.equal(signIn.ok, true);
  assert.equal(standaloneLocks.length, locksBefore);
  assert.ok(idleAlarms(alarms) > 0);
  assert.equal(alarms.cleared.length, clearsBefore);
});

test("a fresh router on the desktop route locks the standalone vault on its first activity only", async () => {
  const hosts = new FakeNativeHostFactory({ items: [makeItem("plain", null)] });
  const { router, alarms, standaloneLocks } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(standaloneLocks.length, 1);
  await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(standaloneLocks.length, 1);
  assert.equal(idleAlarms(alarms), 0);
});

function countingHostFactory() {
  const hostLocks = { count: 0 };
  const hosts = new FakeNativeHostFactory({
    items: [makeItem("plain", null)],
    handlers: {
      lock: async (_frame, host) => {
        hostLocks.count += 1;
        host.status = "locked";
        return host.statusResult();
      },
    },
  });
  return { hosts, hostLocks };
}

test("under auto, an idle alarm set while standalone locks the standalone vault and not the Mac app once the route moved to the desktop", async () => {
  const { hosts, hostLocks } = countingHostFactory();
  hosts.available = false;
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.updateSettings({ transportPreference: "auto" });
  assert.equal(idleAlarms(alarms), 1);

  hosts.available = true;
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok && status.result.transport, "native");
  const locksBefore = standaloneLocks.length;
  const capture = { title: "Login", username: "octocat", password: "captured-secret" };
  await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, contentSender());

  await router.handleAlarm("rc.idle-lock");
  assert.equal(hostLocks.count, 0);
  assert.equal(standaloneLocks.length, locksBefore + 1);
  const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, contentSender());
  assert.equal(taken.ok && taken.result.capture, null);
});

test("under auto, with the route on the standalone vault and a connected host, the idle alarm locks both", async () => {
  const { hosts, hostLocks } = countingHostFactory();
  hosts.config.initialStatus = "signedOut";
  const { router, alarms, standaloneLocks } = await makeRouter({ connectNative: hosts.connect });
  await router.updateSettings({ transportPreference: "auto" });
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok && status.result.transport, "wasm");
  assert.equal(idleAlarms(alarms) > 0, true);
  const locksBefore = standaloneLocks.length;

  await router.handleAlarm("rc.idle-lock");
  assert.equal(hostLocks.count, 1);
  assert.equal(standaloneLocks.length, locksBefore + 1);
});

const cardStatus = { type: "vault:getStatus", cardFill: true } as const;

async function cardSession(router: VaultRouter) {
  const response = await router.handleRuntimeMessage(cardStatus, popupSender);
  assert.ok(response.ok && response.result.cardSession);
  return response.result.cardSession;
}

test("card consent cannot survive standalone lock, idle lock or sign-out even if status looks unchanged", async () => {
  const { router } = await makeRouter();
  const initial = await cardSession(router);
  assert.equal(await cardSession(router), initial);
  const fromContent = await router.handleRuntimeMessage(cardStatus, contentSender());
  assert.ok(fromContent.ok);
  assert.equal(fromContent.result.cardSession, undefined);
  await router.lock();
  const afterLock = await cardSession(router);
  assert.notEqual(afterLock, initial);
  await router.handleAlarm("rc.idle-lock");
  const afterIdle = await cardSession(router);
  assert.notEqual(afterIdle, afterLock);
  await router.signOut();
  assert.notEqual(await cardSession(router), afterIdle);
});

test("a desktop lock invalidates pending card consent across an immediate unlock", async () => {
  const hosts = new FakeNativeHostFactory();
  const { router } = await makeRouter({ transport: "native", connectNative: hosts.connect });
  await router.unlockWithBiometrics();
  const initial = await cardSession(router);
  hosts.current.pushLocked();
  await flushMicrotasks();
  hosts.current.status = "unlocked";
  assert.notEqual(await cardSession(router), initial);
});
