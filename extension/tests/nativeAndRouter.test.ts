import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import { ClipboardService } from "../src/background/clipboard.ts";
import { dispatchQuickFill } from "../src/background/quickFill.ts";
import { isFillableFrameUrl, selectMatchingFrameIds } from "../src/shared/frames.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import { VaultError, DEFAULT_SETTINGS, type VaultItem } from "../src/shared/types.ts";
import { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms, readBuiltWasmBytes } from "./testHelpers.ts";

test("NativeClient sends expected protocol frames, maps errors, and detects unavailable host", async () => {
  const requests: Array<{ app: string; payload: Record<string, unknown> }> = [];
  const client = new NativeClient({
    sendNativeMessage: async (app, msg) => {
      const payload = msg as Record<string, unknown>;
      requests.push({ app, payload });
      if (payload.method === "ping") {
        return {
          id: payload.id,
          ok: true,
          result: {
            status: "unlocked",
            email: "alice@example.com",
            baseUrl: "https://vault.example",
            canUnlockWithBiometrics: true,
            lastSyncAt: "2026-05-01T00:00:00Z",
            version: "0.1.0",
          },
        };
      }
      if (payload.method === "listItemsForUri") {
        return {
          id: payload.id,
          ok: true,
          result: {
            items: [
              {
                id: "item-1",
                name: "GitHub",
                cipherType: "login",
                folderId: null,
                favorite: true,
                reprompt: null,
                username: "octocat",
                uris: [{ uri: "https://github.com", matchType: 0 }],
                hasTotp: true,
                score: 120000,
                domainMatched: true,
                matchedFields: ["domainContext"],
              },
            ],
          },
        };
      }
      if (payload.method === "unlockWithPassword") {
        const params = payload.params as { masterPassword: string };
        return {
          id: payload.id,
          ok: false,
          error: {
            code: "authFailed",
            message: `Invalid password ${params.masterPassword}`,
          },
        };
      }
      return {
        id: payload.id,
        ok: false,
        error: { code: "invalidRequest", message: "Unknown method" },
      };
    },
  });

  const status = await client.ping();
  assert.equal(status.status, "unlocked");
  assert.equal(status.canUnlockWithBiometrics, true);
  assert.equal(requests[0]?.app, "io.damao.realcoffee");
  assert.equal(requests[0]?.payload.method, "ping");

  const items = await client.listItemsForUri("https://github.com");
  assert.equal(items.length, 1);
  assert.equal(items[0]?.id, "item-1");

  const canaryPw = "CANARY_NATIVE_PW_555";
  await assert.rejects(
    () => client.unlockWithPassword(canaryPw),
    (err: unknown) => {
      assert.ok(err instanceof VaultError);
      assert.equal(err.code, "authFailed");
      assert.equal(err.message.includes(canaryPw), false);
      return true;
    },
  );

  const missingHostClient = new NativeClient({
    sendNativeMessage: async () => {
      throw new Error("Specified native messaging host not found.");
    },
  });
  await assert.rejects(
    () => missingHostClient.ping(),
    (err: unknown) => {
      assert.ok(err instanceof VaultError);
      assert.equal(err.code, "nativeUnavailable");
      return true;
    },
  );

  const timeoutClient = new NativeClient({
    timeoutMs: 20,
    sendNativeMessage: async () =>
      await new Promise(() => {}),
  });
  await assert.rejects(
    () => timeoutClient.ping(),
    (err: unknown) => {
      assert.ok(err instanceof VaultError);
      assert.equal(err.code, "nativeUnavailable");
      return true;
    },
  );
});

test("VaultRouter routes to native when available and auto-falls back to standalone WASM when unavailable", async () => {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();
  const alarms = new MockAlarms();
  const settingsStore = new SettingsStore(localStorage);

  const standalone = new StandaloneVault({
    wasm,
    localStorage,
    sessionStorage,
  });

  let nativeReachable = true;
  let nativeStatusValue: "unlocked" | "locked" | "signedOut" = "unlocked";
  const nativeCalls: string[] = [];

  const nativeClient = new NativeClient({
    sendNativeMessage: async (_app, msg) => {
      const payload = msg as { id: string; method: string; params?: Record<string, unknown> };
      nativeCalls.push(payload.method);
      if (!nativeReachable) {
        throw new Error("Specified native messaging host not found.");
      }
      if (payload.method === "ping" || payload.method === "getStatus") {
        return {
          id: payload.id,
          ok: true,
          result: {
            status: nativeStatusValue,
            email: nativeStatusValue === "signedOut" ? null : "native@example.com",
            baseUrl: nativeStatusValue === "signedOut" ? null : "https://native.example",
            canUnlockWithBiometrics: nativeStatusValue !== "signedOut",
            lastSyncAt: null,
            version: "0.1.0",
          },
        };
      }
      if (payload.method === "generatePassword") {
        return {
          id: payload.id,
          ok: true,
          result: { password: "native-generated-password" },
        };
      }
      if (payload.method === "listItemsForUri") {
        if (nativeStatusValue === "locked") {
          return {
            id: payload.id,
            ok: false,
            error: { code: "locked", message: "Vault is locked." },
          };
        }
        return {
          id: payload.id,
          ok: true,
          result: { items: [] },
        };
      }
      return {
        id: payload.id,
        ok: false,
        error: { code: "invalidRequest", message: "unsupported in mock" },
      };
    },
  });

  const copiedTexts: string[] = [];
  let clearCount = 0;
  const clipboard = new ClipboardService({
    alarms,
    settingsStore,
    writeClipboard: async (text) => {
      copiedTexts.push(text);
    },
    clearClipboard: async () => {
      clearCount += 1;
    },
  });

  const router = new VaultRouter({
    nativeClient,
    standaloneVault: standalone,
    wasmClient: wasm,
    settingsStore,
    alarms,
    clipboard,
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
  });

  const nativeStatusResp = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(nativeStatusResp.ok, true);
  if (nativeStatusResp.ok) {
    assert.equal(nativeStatusResp.result.transport, "native");
    assert.equal(nativeStatusResp.result.nativeAvailable, true);
    assert.equal(nativeStatusResp.result.status, "unlocked");
  }

  const nativePwResp = await router.handleRuntimeMessage({ type: "vault:generatePassword" }, popupSender);
  assert.equal(nativePwResp.ok, true);
  if (nativePwResp.ok) {
    assert.equal(nativePwResp.result.password, "native-generated-password");
  }

  nativeStatusValue = "locked";
  const lockedResp = await router.handleRuntimeMessage({
    type: "vault:listItemsForUri",
    uri: "https://github.com",
  }, popupSender);
  assert.equal(lockedResp.ok, false);
  if (!lockedResp.ok) {
    assert.equal(lockedResp.error.code, "locked");
  }

  nativeReachable = false;
  const fallbackStatusResp = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(fallbackStatusResp.ok, true);
  if (fallbackStatusResp.ok) {
    assert.equal(fallbackStatusResp.result.transport, "wasm");
    assert.equal(fallbackStatusResp.result.nativeAvailable, false);
    assert.equal(fallbackStatusResp.result.status, "signedOut");
  }

  const wasmPwResp = await router.handleRuntimeMessage({
    type: "vault:generatePassword",
    options: { length: 18 },
  }, popupSender);
  assert.equal(wasmPwResp.ok, true);
  if (wasmPwResp.ok) {
    assert.equal(wasmPwResp.result.password.length, 18);
  }

  nativeReachable = true;
  nativeStatusValue = "unlocked";
  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { ...DEFAULT_SETTINGS, transportPreference: "wasm" },
  }, popupSender);
  const forcedWasmStatus = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(forcedWasmStatus.ok, true);
  if (forcedWasmStatus.ok) {
    assert.equal(forcedWasmStatus.result.transport, "wasm");
    assert.equal(forcedWasmStatus.result.nativeAvailable, true);
  }

  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { transportPreference: "native" },
  }, popupSender);
  nativeReachable = false;
  const strictNativeErr = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(strictNativeErr.ok, false);
  if (!strictNativeErr.ok) {
    assert.equal(strictNativeErr.error.code, "nativeUnavailable");
  }

  const copyResp = await router.handleRuntimeMessage({
    type: "clipboard:copy",
    text: "copied-secret-value",
    clearAfterSeconds: 20,
    isSensitive: true,
  }, popupSender);
  assert.equal(copyResp.ok, true);
  assert.deepEqual(copiedTexts, ["copied-secret-value"]);
  assert.ok(alarms.created.some((a) => a.name === "rc.clipboard-clear"));

  await router.handleAlarm("rc.clipboard-clear");
  assert.equal(clearCount, 1);

  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { transportPreference: "auto", lockTimeoutMinutes: 10 },
  }, popupSender);
  nativeReachable = true;
  nativeStatusValue = "signedOut";
  const autoSignedOutStatus = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(autoSignedOutStatus.ok, true);
  if (autoSignedOutStatus.ok) {
    assert.equal(autoSignedOutStatus.result.transport, "native");
    assert.equal(autoSignedOutStatus.result.status, "signedOut");
  }

  nativeReachable = false;
  const bioErr = await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  assert.equal(bioErr.ok, false);
  if (!bioErr.ok) {
    assert.equal(bioErr.error.code, "biometricsUnavailable");
  }

  const badMsg = await router.handleRuntimeMessage(null, popupSender);
  assert.equal(badMsg.ok, false);
  if (!badMsg.ok) {
    assert.equal(badMsg.error.code, "invalidRequest");
  }

  const touchResp = await router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(touchResp.ok, true);
  assert.ok(alarms.created.some((a) => a.name === "rc.idle-lock" && a.delayInMinutes === 10));

  assert.ok(nativeCalls.includes("ping"));
});

test("NativeClient and VaultRouter route passkey_list, passkey_create, and passkey_assert across Native and WASM", async () => {
  const nativeRequests: Array<{ method: string; params?: Record<string, unknown> }> = [];
  const nativeClient = new NativeClient({
    sendNativeMessage: async (_app, msg) => {
      const payload = msg as { id: string; method: string; params?: Record<string, unknown> };
      nativeRequests.push({ method: payload.method, params: payload.params });
      if (payload.method === "ping" || payload.method === "getStatus") {
        return {
          id: payload.id,
          ok: true,
          result: {
            status: "unlocked",
            email: "native@example.com",
            baseUrl: "https://native.example",
            canUnlockWithBiometrics: true,
            lastSyncAt: null,
            version: "0.1.0",
          },
        };
      }
      if (payload.method === "passkey_list") {
        return {
          id: payload.id,
          ok: true,
          result: {
            passkeys: [
              {
                itemId: "native-item-1",
                itemName: "GitHub",
                username: "octocat",
                credentialId: "Y3JlZC0x",
                vaultCredentialId: "cred-uuid-1",
                rpId: "github.com",
                rpName: "GitHub",
                userName: "octocat",
                userDisplayName: "Octocat",
                creationDate: "2026-05-01T00:00:00Z",
                discoverable: true,
                credentialIndex: 0,
              },
            ],
          },
        };
      }
      if (payload.method === "passkey_create") {
        return {
          id: payload.id,
          ok: true,
          result: {
            itemId: "native-item-2",
            itemName: "Example",
            id: "bmV3LWNyZWQ",
            rawId: "bmV3LWNyZWQ",
            clientDataJson: "Y2xpZW50",
            authenticatorData: "YXV0aA",
            attestationObject: "YXR0",
            publicKeySpki: "c3BraQ",
            algorithm: -7,
            transports: ["internal"],
          },
        };
      }
      if (payload.method === "passkey_assert") {
        return {
          id: payload.id,
          ok: true,
          result: {
            itemId: "native-item-1",
            itemName: "GitHub",
            id: "Y3JlZC0x",
            rawId: "Y3JlZC0x",
            clientDataJson: "Y2xpZW50LWFzc2VydA",
            authenticatorData: "YXV0aC1hc3NlcnQ",
            signature: "c2lnbmF0dXJl",
            userHandle: "dXNlci0x",
            counterUpdated: true,
          },
        };
      }
      return {
        id: payload.id,
        ok: false,
        error: { code: "invalidRequest", message: "Unsupported method" },
      };
    },
  });

  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();
  const settingsStore = new SettingsStore(localStorage);
  const standalone = new StandaloneVault({ wasm, localStorage, sessionStorage });
  const router = new VaultRouter({
    nativeClient,
    standaloneVault: standalone,
    wasmClient: wasm,
    settingsStore,
    alarms: new MockAlarms(),
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
  });

  const listRes = await router.handleRuntimeMessage({
    type: "vault:listPasskeysForRp",
    rpId: "github.com",
    allowCredentialIds: ["Y3JlZC0x"],
  }, popupSender);
  assert.equal(listRes.ok, true);
  if (listRes.ok) {
    assert.equal(listRes.result.passkeys.length, 1);
    assert.equal(listRes.result.passkeys[0]?.credentialId, "Y3JlZC0x");
  }

  const createRes = await router.handleRuntimeMessage({
    type: "vault:createPasskey",
    request: {
      rpId: "example.com",
      rpName: "Example",
      userHandle: "dXNlci0x",
      userName: "alice@example.com",
      challenge: "Y2hhbGxlbmdl",
      origin: "https://example.com",
    },
  }, popupSender);
  assert.equal(createRes.ok, true);
  if (createRes.ok) {
    assert.equal(createRes.result.itemId, "native-item-2");
    assert.equal(createRes.result.algorithm, -7);
  }

  const assertRes = await router.handleRuntimeMessage({
    type: "vault:assertPasskey",
    request: {
      itemId: "native-item-1",
      credentialId: "Y3JlZC0x",
      rpId: "github.com",
      challenge: "Y2hhbGxlbmdl",
      origin: "https://github.com",
    },
  }, popupSender);
  assert.equal(assertRes.ok, true);
  if (assertRes.ok) {
    assert.equal(assertRes.result.signature, "c2lnbmF0dXJl");
    assert.equal(assertRes.result.counterUpdated, true);
  }

  assert.deepEqual(
    nativeRequests.filter((r) => r.method.startsWith("passkey_")).map((r) => r.method),
    ["passkey_list", "passkey_create", "passkey_assert"],
  );
});

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;

function makeFullItem(id: string, host: string): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: "folder-1",
    cipherType: "login",
    name: `Item ${id}`,
    notes: "private notes",
    favorite: false,
    reprompt: null,
    fields: [{ name: "pin", fieldType: "hidden", value: "4242", linkedId: null }],
    login: {
      username: "alice",
      password: `pw-${id}`,
      totp: "JBSWY3DPEHPK3PXP",
      uris: [{ uri: `https://${host}/login`, matchType: null }],
      fido2Credentials: [
        {
          credentialId: "cred",
          keyType: "public-key",
          keyAlgorithm: "ECDSA",
          keyCurve: "P-256",
          keyValue: "PRIVATE-KEY-MATERIAL",
          rpId: host,
          userHandle: null,
          userName: null,
          counter: "0",
          rpName: null,
          userDisplayName: null,
          discoverable: "true",
          creationDate: null,
        },
      ],
    },
    secureNote: null,
    card: {
      cardholderName: "A",
      brand: null,
      number: "4111",
      expMonth: null,
      expYear: null,
      code: "123",
    },
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

function makeBackend() {
  const items = [makeFullItem("gh", "github.com"), makeFullItem("bank", "bank.example")];
  const calls: string[] = [];
  const created: unknown[] = [];
  const updated: unknown[] = [];
  const listedUris: string[] = [];
  const passkeyRequests: unknown[] = [];
  const status = {
    status: "unlocked",
    transport: "wasm",
    nativeAvailable: true,
    email: "alice@example.com",
    baseUrl: "https://vault.example",
    canUnlockWithBiometrics: true,
    lastSyncAt: "2026-01-01T00:00:00Z",
    version: "0.1.0",
  };
  const record = (name: string) => {
    calls.push(name);
  };
  const backend = {
    async ping() {
      return { ...status, transport: "native" };
    },
    async isAvailable() {
      return true;
    },
    async getStatus() {
      record("getStatus");
      return { ...status };
    },
    async listItemsForUri(uri: string) {
      record("listItemsForUri");
      listedUris.push(uri);
      const host = new URL(uri).hostname;
      return items
        .filter((item) => item.login?.uris.some((entry) => entry.uri?.includes(host)))
        .map((item) => ({
          id: item.id,
          name: item.name,
          cipherType: item.cipherType,
          folderId: item.folderId,
          favorite: false,
          reprompt: null,
          username: item.login?.username ?? null,
          uris: item.login?.uris ?? [],
          hasTotp: true,
          score: 1,
          domainMatched: true,
          matchedFields: ["domainContext"],
        }));
    },
    async getItem(id: string) {
      record("getItem");
      const item = items.find((entry) => entry.id === id);
      if (!item) {
        throw new VaultError("notFound", "missing");
      }
      return structuredClone(item);
    },
    async generateTotp() {
      record("generateTotp");
      return { code: "123456", periodSeconds: 30, remainingSeconds: 10 };
    },
    async createItem(item: unknown) {
      record("createItem");
      created.push(item);
      return makeFullItem("new", "github.com");
    },
    async updateItem(item: { id: string }) {
      record("updateItem");
      updated.push(item);
      return makeFullItem(item.id, "github.com");
    },
    async searchItems() {
      record("searchItems");
      return [];
    },
    async listPasskeysForRp() {
      record("listPasskeysForRp");
      return [];
    },
    async createPasskey(request: unknown) {
      record("createPasskey");
      passkeyRequests.push(request);
      return { itemId: "gh" };
    },
    async assertPasskey(request: unknown) {
      record("assertPasskey");
      passkeyRequests.push(request);
      return { itemId: "gh" };
    },
    async unlockWithBiometrics() {
      record("unlockWithBiometrics");
      return { ...status };
    },
    async lock() {
      record("lock");
      return { ...status, status: "locked" };
    },
    async signOut() {
      record("signOut");
      return { ...status, status: "signedOut" };
    },
    async sync() {
      record("sync");
      return { ciphers: 0, folders: 0, collections: 0, syncedAtMs: 0, lastSyncAt: null };
    },
    async listFolders() {
      record("listFolders");
      return [];
    },
    async generatePassword() {
      record("generatePassword");
      return { password: "x" };
    },
    async generatePassphrase() {
      record("generatePassphrase");
      return { passphrase: "x" };
    },
    async analyzeVault() {
      record("analyzeVault");
      return {};
    },
    async listApiKeyNotes() {
      record("listApiKeyNotes");
      return [];
    },
    async isApiKeyNote() {
      record("isApiKeyNote");
      return false;
    },
    async extractApiKeyNote() {
      record("extractApiKeyNote");
      return null;
    },
    async signIn() {
      record("signIn");
      return { status: "unlocked" };
    },
    async unlockWithPassword() {
      record("unlockWithPassword");
      return { ...status };
    },
  };
  return { backend, calls, created, updated, listedUris, passkeyRequests };
}

type FrameTarget = { tabId: number; frameIds: number[] } | undefined;

async function makeAuthzRouter(
  transport: "native" | "wasm",
  extra: {
    frames?: Array<{ frameId: number; parentFrameId: number; url: string }>;
    sendToFrame?: (tabId: number, message: { type: string }, frameId: number) => Promise<unknown>;
    now?: () => number;
  } = {},
) {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const settingsStore = new SettingsStore(localStorage);
  await settingsStore.save({ transportPreference: transport });
  const fake = makeBackend();
  const copies: Array<{ text: string; target: FrameTarget }> = [];
  const clipboard = new ClipboardService({
    alarms: new MockAlarms(),
    settingsStore,
    writeClipboard: async (text, target) => {
      copies.push({ text, target });
    },
  });
  const frames = extra.frames ?? [
    { frameId: 0, parentFrameId: -1, url: "https://github.com/login" },
    { frameId: 2, parentFrameId: 0, url: "https://evil.example/frame" },
    { frameId: 3, parentFrameId: 0, url: "about:blank" },
  ];
  const router = new VaultRouter({
    nativeClient: fake.backend as unknown as NativeClient,
    standaloneVault: fake.backend as unknown as StandaloneVault,
    wasmClient: wasm,
    settingsStore,
    alarms: new MockAlarms(),
    clipboard,
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
    getFrames: async () => frames,
    getActiveTabId: async () => 5,
    sendToFrame: extra.sendToFrame as never,
    now: extra.now,
  });
  return { router, ...fake, copies };
}

function contentSender(url: string, frameId = 0, tabId = 5) {
  return { id: EXT_ID, url, origin: new URL(url).origin, frameId, tab: { id: tabId } };
}

const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };

test("handleRuntimeMessage denies a missing or malformed sender", async () => {
  const ctx = await makeAuthzRouter("wasm");
  for (const sender of [undefined, null, "popup", 7] as unknown[]) {
    const res = await ctx.router.handleRuntimeMessage(
      { type: "vault:getStatus" },
      sender as never,
    );
    assert.equal(res.ok, false);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden");
    }
  }
  assert.deepEqual(ctx.calls, []);
});

test("RP IDs are normalized like rc-core: trailing dots, public suffixes", async () => {
  const ctx = await makeAuthzRouter("wasm");
  const sender = contentSender("https://login.github.com/session");
  const dotted = await ctx.router.handleRuntimeMessage(
    { type: "vault:createPasskey", request: { rpId: "GitHub.com.", userHandle: "u", userName: "n" } },
    sender,
  );
  assert.equal(dotted.ok, true);
  assert.equal((ctx.passkeyRequests[0] as { rpId: string }).rpId, "github.com");

  const dottedHost = contentSender("https://github.com./login");
  const hostRes = await ctx.router.handleRuntimeMessage(
    { type: "vault:listPasskeysForRp", rpId: "github.com" },
    dottedHost,
  );
  assert.equal(hostRes.ok, true);
  const bothRes = await ctx.router.handleRuntimeMessage(
    { type: "vault:assertPasskey", request: { rpId: "github.com." } },
    dottedHost,
  );
  assert.equal(bothRes.ok, true);
  assert.equal((ctx.passkeyRequests[1] as { rpId: string }).rpId, "github.com");

  for (const rpId of ["com", "com.", "co.uk", "github.com:443", "evil.github.com", ""]) {
    const res = await ctx.router.handleRuntimeMessage(
      { type: "vault:listPasskeysForRp", rpId },
      sender,
    );
    assert.equal(res.ok, false, rpId);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden", rpId);
    }
  }
});

test("vault:requestQuickFill is a one-shot continuation of a quick-fill command", async () => {
  const pushes: Array<{ tabId: number; message: unknown; frameId: number }> = [];
  let clock = 1_000;
  const frames = [
    { frameId: 0, parentFrameId: -1, url: "https://top.example/page" },
    { frameId: 2, parentFrameId: 0, url: "https://github.com/embed" },
    { frameId: 3, parentFrameId: 0, url: "https://evil.example/frame" },
  ];
  const ctx = await makeAuthzRouter("wasm", {
    frames,
    now: () => clock,
    sendToFrame: async (tabId, message, frameId) => {
      pushes.push({ tabId, message, frameId });
    },
  });
  const top = contentSender("https://top.example/page", 0, 5);
  const request = () => ctx.router.handleRuntimeMessage({ type: "vault:requestQuickFill" }, top);
  const assertForbidden = (res: Awaited<ReturnType<typeof request>>) => {
    assert.equal(res.ok, false);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden");
    }
  };

  assertForbidden(await request());
  assert.deepEqual(pushes, []);

  assert.deepEqual(await ctx.router.startQuickFill(5), [2]);
  assertForbidden(await request());

  const noMatchPushes: unknown[] = [];
  const noMatch = await makeAuthzRouter("wasm", {
    frames: [frames[0]!, frames[2]!],
    now: () => clock,
    sendToFrame: async (tabId, message, frameId) => {
      noMatchPushes.push({ tabId, message, frameId });
    },
  });
  assert.deepEqual(await noMatch.router.startQuickFill(5), [0]);
  noMatchPushes.length = 0;
  const noMatchRequest = await noMatch.router.handleRuntimeMessage(
    { type: "vault:requestQuickFill" },
    top,
  );
  assert.equal(noMatchRequest.ok, true);
  if (noMatchRequest.ok) {
    assert.deepEqual(noMatchRequest.result, { frameIds: [] });
  }
  assert.deepEqual(noMatchPushes, []);
  assertForbidden(
    await noMatch.router.handleRuntimeMessage({ type: "vault:requestQuickFill" }, top),
  );
});

test("vault:requestQuickFill after a locked fallback pushes to the matching iframe once", async () => {
  const pushes: Array<{ tabId: number; frameId: number }> = [];
  let clock = 0;
  let unlocked = false;
  const frames = [
    { frameId: 0, parentFrameId: -1, url: "https://top.example/page" },
    { frameId: 2, parentFrameId: 0, url: "https://github.com/embed" },
  ];
  const ctx = await makeAuthzRouter("wasm", {
    frames,
    now: () => clock,
    sendToFrame: async (tabId, _message, frameId) => {
      pushes.push({ tabId, frameId });
    },
  });
  const original = ctx.router.hasMatchingLogin.bind(ctx.router);
  ctx.router.hasMatchingLogin = async (url) => {
    if (!unlocked) {
      throw new VaultError("locked", "locked");
    }
    return original(url);
  };
  const top = contentSender("https://top.example/page", 0, 5);
  const request = (sender = top) =>
    ctx.router.handleRuntimeMessage({ type: "vault:requestQuickFill" }, sender);

  assert.deepEqual(await ctx.router.startQuickFill(5), [0]);
  assert.deepEqual(pushes, [{ tabId: 5, frameId: 0 }]);
  pushes.length = 0;

  const other = await request(contentSender("https://top.example/page", 0, 6));
  assert.equal(other.ok, false);

  unlocked = true;
  const first = await request();
  assert.equal(first.ok, true);
  assert.deepEqual(pushes, [{ tabId: 5, frameId: 2 }]);
  pushes.length = 0;

  const second = await request();
  assert.equal(second.ok, false);
  if (!second.ok) {
    assert.equal(second.error.code, "forbidden");
  }
  assert.deepEqual(pushes, []);

  unlocked = false;
  await ctx.router.startQuickFill(5);
  pushes.length = 0;
  unlocked = true;
  clock += 60_001;
  const expired = await request();
  assert.equal(expired.ok, false);
  if (!expired.ok) {
    assert.equal(expired.error.code, "forbidden");
  }
  assert.deepEqual(pushes, []);
});

test("vault:requestQuickFill sent before the top frame answers the fallback push is accepted", async () => {
  const pushes: Array<{ tabId: number; frameId: number }> = [];
  let unlocked = false;
  let continuation: Awaited<ReturnType<VaultRouter["handleRuntimeMessage"]>> | undefined;
  const frames = [
    { frameId: 0, parentFrameId: -1, url: "https://top.example/page" },
    { frameId: 2, parentFrameId: 0, url: "https://github.com/embed" },
  ];
  const top = contentSender("https://top.example/page", 0, 5);
  const ctx = await makeAuthzRouter("wasm", {
    frames,
    sendToFrame: async (tabId, _message, frameId) => {
      pushes.push({ tabId, frameId });
      if (frameId === 0 && continuation === undefined) {
        unlocked = true;
        continuation = await ctx.router.handleRuntimeMessage({ type: "vault:requestQuickFill" }, top);
      }
    },
  });
  const original = ctx.router.hasMatchingLogin.bind(ctx.router);
  ctx.router.hasMatchingLogin = async (url) => {
    if (!unlocked) {
      throw new VaultError("locked", "locked");
    }
    return original(url);
  };

  assert.deepEqual(await ctx.router.startQuickFill(5), [0]);
  assert.equal(continuation?.ok, true);
  assert.deepEqual(pushes, [
    { tabId: 5, frameId: 0 },
    { tabId: 5, frameId: 2 },
  ]);
});

test("vault:requestQuickFill is refused from child frames and extension pages", async () => {
  const pushes: unknown[] = [];
  const ctx = await makeAuthzRouter("wasm", {
    sendToFrame: async (...args) => {
      pushes.push(args);
    },
  });
  const child = await ctx.router.handleRuntimeMessage(
    { type: "vault:requestQuickFill" },
    contentSender("https://github.com/embed", 2, 5),
  );
  const popup = await ctx.router.handleRuntimeMessage({ type: "vault:requestQuickFill" }, popupSender);
  for (const res of [child, popup]) {
    assert.equal(res.ok, false);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden");
    }
  }
  assert.deepEqual(pushes, []);
});

test("dispatchQuickFill skips the frame 0 fallback when asked", async () => {
  const sent: number[] = [];
  const deps = {
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: "https://top.example/" }],
    hasMatch: async () => false,
    send: async (_tab: number, _msg: unknown, frameId: number) => {
      sent.push(frameId);
    },
  };
  assert.deepEqual(await dispatchQuickFill(5, deps, { fallbackToTopFrame: false }), []);
  assert.deepEqual(sent, []);
  assert.deepEqual(await dispatchQuickFill(5, deps), [0]);
  assert.deepEqual(sent, [0]);
});

for (const transport of ["native", "wasm"] as const) {
  test(`content-script senders cannot call privileged types (${transport})`, async () => {
    const ctx = await makeAuthzRouter(transport);
    const sender = contentSender("https://github.com/login");
    const privileged: RuntimeRequest[] = [
      { type: "vault:searchItems", query: "" },
      { type: "vault:updateSettings", settings: { lockTimeoutMinutes: 0 } },
      { type: "vault:signIn", baseUrl: "https://x.example", email: "a@b.c", masterPassword: "pw" },
      { type: "vault:signOut" },
      { type: "vault:unlockWithPassword", masterPassword: "pw" },
      { type: "vault:lock" },
      { type: "vault:sync" },
      { type: "vault:listFolders" },
      { type: "vault:generatePassword" },
      { type: "vault:generatePassphrase" },
      { type: "vault:analyzeVault" },
      { type: "vault:isApiKeyNote", item: makeFullItem("gh", "github.com") },
      { type: "vault:extractApiKeyNote", item: makeFullItem("gh", "github.com") },
      { type: "vault:listApiKeyNotes" },
      {
        type: "vault:createApiKeyNote",
        spec: { name: "k", provider: "p", credential: "c" } as never,
      },
      { type: "vault:touchActivity" },
      { type: "clipboard:clear" },
    ];
    for (const req of privileged) {
      const res = await ctx.router.handleRuntimeMessage(req, sender);
      assert.equal(res.ok, false, req.type);
      if (!res.ok) {
        assert.equal(res.error.code, "forbidden", req.type);
      }
    }
    assert.deepEqual(ctx.calls, []);

    const arbitrary = await ctx.router.handleRuntimeMessage(
      { type: "vault:getItem", id: "bank" },
      sender,
    );
    assert.equal(arbitrary.ok, false);
    if (!arbitrary.ok) {
      assert.equal(arbitrary.error.code, "forbidden");
    }
    assert.equal(JSON.stringify(ctx.calls).includes("getItem"), false);
  });

  test(`content sender fill data is limited to matching items and stripped (${transport})`, async () => {
    const ctx = await makeAuthzRouter(transport);
    const sender = contentSender("https://github.com/login");

    const res = await ctx.router.handleRuntimeMessage(
      { type: "vault:getItem", id: "gh", recordUsage: true },
      sender,
    );
    assert.equal(res.ok, true);
    if (res.ok) {
      const item = res.result.item;
      assert.equal(item.login?.password, "pw-gh");
      assert.equal(item.login?.username, "alice");
      assert.equal(item.notes, null);
      assert.deepEqual(item.fields, []);
      assert.equal(item.card, null);
      assert.equal(item.identity, null);
      assert.equal(item.login?.totp, "redacted");
      assert.equal(item.totpCode?.code, "123456");
      const serialized = JSON.stringify(item);
      assert.equal(serialized.includes("PRIVATE-KEY-MATERIAL"), false);
      assert.equal(serialized.includes("keyValue"), false);
      assert.equal(serialized.includes("JBSWY3DPEHPK3PXP"), false);
      assert.equal(serialized.includes("private notes"), false);
      assert.equal(serialized.includes("4242"), false);
    }

    const other = await ctx.router.handleRuntimeMessage(
      { type: "vault:getItem", id: "bank" },
      sender,
    );
    assert.equal(other.ok, false);
    if (!other.ok) {
      assert.equal(other.error.code, "forbidden");
    }
    const totp = await ctx.router.handleRuntimeMessage(
      { type: "vault:generateTotp", itemId: "bank" },
      sender,
    );
    assert.equal(totp.ok, false);
    const secretTotp = await ctx.router.handleRuntimeMessage(
      { type: "vault:generateTotp", secret: "JBSWY3DPEHPK3PXP" },
      sender,
    );
    assert.equal(secretTotp.ok, false);
    const ownTotp = await ctx.router.handleRuntimeMessage(
      { type: "vault:generateTotp", itemId: "gh" },
      sender,
    );
    assert.equal(ownTotp.ok, true);
  });

  test(`content sender page URL comes from the sender and payload URLs must agree (${transport})`, async () => {
    const ctx = await makeAuthzRouter(transport);
    const sender = contentSender("https://github.com/login");

    const mismatch = await ctx.router.handleRuntimeMessage(
      { type: "vault:listItemsForUri", uri: "https://bank.example/login" },
      sender,
    );
    assert.equal(mismatch.ok, false);
    if (!mismatch.ok) {
      assert.equal(mismatch.error.code, "forbidden");
    }
    assert.deepEqual(ctx.listedUris, []);

    const ok = await ctx.router.handleRuntimeMessage(
      { type: "vault:listItemsForUri", uri: "https://github.com", matchMode: "never" },
      sender,
    );
    assert.equal(ok.ok, true);
    assert.deepEqual(ctx.listedUris, ["https://github.com/login"]);
    if (ok.ok) {
      assert.deepEqual(
        ok.result.items.map((item) => item.id),
        ["gh"],
      );
    }

    const badCreate = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:createItem",
        item: {
          name: "x",
          cipherType: "login",
          login: { username: "u", password: "p", uris: [{ uri: "https://bank.example" }] },
        },
      },
      sender,
    );
    assert.equal(badCreate.ok, false);
    assert.equal(ctx.created.length, 0);

    const noteCreate = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:createItem",
        item: { name: "n", cipherType: "secureNote", login: { uris: [{ uri: "https://github.com" }] } },
      },
      sender,
    );
    assert.equal(noteCreate.ok, false);
    assert.equal(ctx.created.length, 0);

    const goodCreate = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:createItem",
        item: {
          name: "github.com",
          cipherType: "login",
          notes: "smuggled",
          folderId: "f",
          login: {
            username: "u",
            password: "p",
            totp: "SEED",
            uris: [{ uri: "https://github.com" }],
          },
        },
      },
      sender,
    );
    assert.equal(goodCreate.ok, true);
    assert.deepEqual(ctx.created, [
      {
        cipherType: "login",
        name: "github.com",
        login: {
          username: "u",
          password: "p",
          uris: [{ uri: "https://github.com", matchType: null }],
        },
      },
    ]);

    const badUpdate = await ctx.router.handleRuntimeMessage(
      { type: "vault:updateItem", item: { id: "bank", login: { password: "x" } } },
      sender,
    );
    assert.equal(badUpdate.ok, false);
    const goodUpdate = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:updateItem",
        item: { id: "gh", notes: "smuggled", login: { password: "new", uris: [] } },
      },
      sender,
    );
    assert.equal(goodUpdate.ok, true);
    assert.deepEqual(ctx.updated, [{ id: "gh", login: { username: undefined, password: "new" } }]);
  });

  test(`content sender passkey requests are bound to the sender origin (${transport})`, async () => {
    const ctx = await makeAuthzRouter(transport);
    const sender = contentSender("https://login.github.com/session");

    const badRp = await ctx.router.handleRuntimeMessage(
      { type: "vault:listPasskeysForRp", rpId: "bank.example" },
      sender,
    );
    assert.equal(badRp.ok, false);

    const goodRp = await ctx.router.handleRuntimeMessage(
      { type: "vault:listPasskeysForRp", rpId: "github.com" },
      sender,
    );
    assert.equal(goodRp.ok, true);

    const badOrigin = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:assertPasskey",
        request: { rpId: "github.com", origin: "https://evil.example" },
      },
      sender,
    );
    assert.equal(badOrigin.ok, false);

    const clientData = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:assertPasskey",
        request: { rpId: "github.com", clientDataJson: "Zm9v" },
      },
      sender,
    );
    assert.equal(clientData.ok, false);

    const noOrigin = await ctx.router.handleRuntimeMessage(
      {
        type: "vault:createPasskey",
        request: { rpId: "github.com", userHandle: "u", userName: "n" },
      },
      sender,
    );
    assert.equal(noOrigin.ok, true);
    assert.equal((ctx.passkeyRequests[0] as { origin: string }).origin, "https://login.github.com");
  });

  test(`extension page sender keeps full access (${transport})`, async () => {
    const ctx = await makeAuthzRouter(transport);

    const item = await ctx.router.handleRuntimeMessage(
      { type: "vault:getItem", id: "bank" },
      popupSender,
    );
    assert.equal(item.ok, true);
    if (item.ok) {
      assert.equal(
        item.result.item.login?.fido2Credentials?.[0]?.keyValue,
        "PRIVATE-KEY-MATERIAL",
      );
      assert.equal(item.result.item.notes, "private notes");
    }
    const status = await ctx.router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
    assert.equal(status.ok && status.result.email, "alice@example.com");
    const search = await ctx.router.handleRuntimeMessage(
      { type: "vault:searchItems", query: "" },
      popupSender,
    );
    assert.equal(search.ok, true);
    const sync = await ctx.router.handleRuntimeMessage({ type: "vault:sync" }, popupSender);
    assert.equal(sync.ok, true);
    const settings = await ctx.router.handleRuntimeMessage(
      { type: "vault:updateSettings", settings: { lockTimeoutMinutes: 5 } },
      popupSender,
    );
    assert.equal(settings.ok, true);
  });
}

test("content sender status and settings hide account details", async () => {
  const ctx = await makeAuthzRouter("native");
  const sender = contentSender("https://github.com/login");
  const status = await ctx.router.handleRuntimeMessage({ type: "vault:getStatus" }, sender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.status, "unlocked");
    assert.equal(status.result.email, null);
    assert.equal(status.result.baseUrl, null);
    assert.equal(status.result.lastSyncAt, null);
  }
  const settings = await ctx.router.handleRuntimeMessage({ type: "vault:getSettings" }, sender);
  assert.equal(settings.ok, true);
  if (settings.ok) {
    assert.equal(settings.result.lockTimeoutMinutes, DEFAULT_SETTINGS.lockTimeoutMinutes);
    assert.equal(settings.result.serverUrl, DEFAULT_SETTINGS.serverUrl);
  }
});

test("senders that are neither extension pages nor valid content scripts are rejected", async () => {
  const ctx = await makeAuthzRouter("native");
  const request = { type: "vault:getStatus" } as const;
  const badSenders = [
    { id: "other-extension", url: "https://github.com/", origin: "https://github.com", tab: { id: 1 } },
    { id: EXT_ID, url: "https://github.com/" },
    { id: EXT_ID, url: `${EXT_BASE}popup.html`, tab: { id: 1 } },
    { id: EXT_ID, url: "https://github.com/", origin: "null", tab: { id: 1 } },
    { id: EXT_ID, url: "about:blank", origin: "null", tab: { id: 1 } },
    { id: EXT_ID, url: "https://github.com/", origin: "https://evil.example", tab: { id: 1 } },
    { id: EXT_ID, url: "https://github.com/", origin: "https://github.com", tab: {} },
    { id: EXT_ID, url: "https://github.com/", tab: { id: 1 } },
    { id: EXT_ID },
    {},
  ];
  for (const sender of badSenders) {
    const res = await ctx.router.handleRuntimeMessage(request, sender);
    assert.equal(res.ok, false, JSON.stringify(sender));
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden");
    }
  }
  assert.deepEqual(ctx.calls, []);
});

test("clipboard copy targets the sender frame for content scripts and matching frames for popup copies", async () => {
  const ctx = await makeAuthzRouter("native");

  await ctx.router.handleRuntimeMessage(
    { type: "clipboard:copy", text: "123456", isSensitive: false, clearAfterSeconds: 99999 },
    contentSender("https://github.com/login", 4, 5),
  );
  assert.deepEqual(ctx.copies.at(-1), { text: "123456", target: { tabId: 5, frameIds: [4] } });

  await ctx.router.handleRuntimeMessage(
    { type: "clipboard:copy", text: "pw-gh", itemId: "gh" },
    popupSender,
  );
  assert.deepEqual(ctx.copies.at(-1), { text: "pw-gh", target: { tabId: 5, frameIds: [0] } });

  await ctx.router.handleRuntimeMessage({ type: "clipboard:copy", text: "pw-gh" }, popupSender);
  assert.equal(ctx.copies.at(-1)?.target, undefined);

  await ctx.router.handleRuntimeMessage(
    { type: "clipboard:copy", text: "pw-bank", itemId: "bank" },
    popupSender,
  );
  assert.equal(ctx.copies.at(-1)?.target, undefined);
});

test("clipboard fallback and quick-fill always pass frameId and skip non-matching frames", async () => {
  const sent: Array<{ tabId: number; message: unknown; options: unknown }> = [];
  const globals = globalThis as { chrome?: unknown };
  const original = globals.chrome;
  globals.chrome = {
    tabs: {
      query: async () => [{ id: 5 }],
      sendMessage: async (tabId: number, message: unknown, options: unknown) => {
        sent.push({ tabId, message, options });
      },
    },
  };
  try {
    const settingsStore = new SettingsStore(new MemoryStorageArea());
    const service = new ClipboardService({ alarms: new MockAlarms(), settingsStore });
    await service.copy("secret", { target: { tabId: 5, frameIds: [0, 7] } });
    await service.clear();
    assert.deepEqual(
      sent.map((entry) => entry.options),
      [{ frameId: 0 }, { frameId: 0 }],
    );
  } finally {
    globals.chrome = original;
  }

  const quick: Array<{ tabId: number; frameId: number }> = [];
  const frames = [
    { frameId: 4, parentFrameId: 0, url: "https://github.com/embedded" },
    { frameId: 2, parentFrameId: 0, url: "https://evil.example/frame" },
    { frameId: 0, parentFrameId: -1, url: "https://github.com/login" },
    { frameId: 3, parentFrameId: 0, url: "about:blank" },
    { frameId: 5, parentFrameId: 0, url: "about:srcdoc" },
  ];
  const deps = {
    getFrames: async () => frames,
    hasMatch: async (url: string) => new URL(url).hostname === "github.com",
    send: async (tabId: number, _message: unknown, frameId: number) => {
      quick.push({ tabId, frameId });
    },
  };
  assert.deepEqual(await dispatchQuickFill(5, deps), [0, 4]);
  assert.deepEqual(quick, [
    { tabId: 5, frameId: 0 },
    { tabId: 5, frameId: 4 },
  ]);

  quick.length = 0;
  assert.deepEqual(await dispatchQuickFill(5, { ...deps, hasMatch: async () => false }), [0]);
  assert.deepEqual(quick, [{ tabId: 5, frameId: 0 }]);

  quick.length = 0;
  const locked = await dispatchQuickFill(5, {
    ...deps,
    hasMatch: async () => {
      throw new VaultError("locked", "locked");
    },
  });
  assert.deepEqual(locked, [0]);
});

test("frame selection never matches about:blank, about:srcdoc, data, blob or javascript frames", async () => {
  const urls = [
    "about:blank",
    "about:srcdoc",
    "data:text/html,x",
    "blob:https://github.com/abc",
    "javascript:void(0)",
    "chrome-extension://abc/popup.html",
    "",
    "https://github.com/login",
  ];
  const frames = urls.map((url, index) => ({ frameId: index + 1, parentFrameId: 0, url }));
  const ids = await selectMatchingFrameIds(frames, async () => true);
  assert.deepEqual(ids, [8]);
  assert.equal(isFillableFrameUrl("http://localhost:8080/"), true);
});
