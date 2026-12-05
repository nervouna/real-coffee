import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import { ClipboardService } from "../src/background/clipboard.ts";
import { VaultError, DEFAULT_SETTINGS } from "../src/shared/types.ts";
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
  });

  const nativeStatusResp = await router.handleRuntimeMessage({ type: "vault:getStatus" });
  assert.equal(nativeStatusResp.ok, true);
  if (nativeStatusResp.ok) {
    assert.equal(nativeStatusResp.result.transport, "native");
    assert.equal(nativeStatusResp.result.nativeAvailable, true);
    assert.equal(nativeStatusResp.result.status, "unlocked");
  }

  const nativePwResp = await router.handleRuntimeMessage({ type: "vault:generatePassword" });
  assert.equal(nativePwResp.ok, true);
  if (nativePwResp.ok) {
    assert.equal(nativePwResp.result.password, "native-generated-password");
  }

  nativeStatusValue = "locked";
  const lockedResp = await router.handleRuntimeMessage({
    type: "vault:listItemsForUri",
    uri: "https://github.com",
  });
  assert.equal(lockedResp.ok, false);
  if (!lockedResp.ok) {
    assert.equal(lockedResp.error.code, "locked");
  }

  nativeReachable = false;
  const fallbackStatusResp = await router.handleRuntimeMessage({ type: "vault:getStatus" });
  assert.equal(fallbackStatusResp.ok, true);
  if (fallbackStatusResp.ok) {
    assert.equal(fallbackStatusResp.result.transport, "wasm");
    assert.equal(fallbackStatusResp.result.nativeAvailable, false);
    assert.equal(fallbackStatusResp.result.status, "signedOut");
  }

  const wasmPwResp = await router.handleRuntimeMessage({
    type: "vault:generatePassword",
    options: { length: 18 },
  });
  assert.equal(wasmPwResp.ok, true);
  if (wasmPwResp.ok) {
    assert.equal(wasmPwResp.result.password.length, 18);
  }

  nativeReachable = true;
  nativeStatusValue = "unlocked";
  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { ...DEFAULT_SETTINGS, transportPreference: "wasm" },
  });
  const forcedWasmStatus = await router.handleRuntimeMessage({ type: "vault:getStatus" });
  assert.equal(forcedWasmStatus.ok, true);
  if (forcedWasmStatus.ok) {
    assert.equal(forcedWasmStatus.result.transport, "wasm");
    assert.equal(forcedWasmStatus.result.nativeAvailable, true);
  }

  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { transportPreference: "native" },
  });
  nativeReachable = false;
  const strictNativeErr = await router.handleRuntimeMessage({ type: "vault:getStatus" });
  assert.equal(strictNativeErr.ok, false);
  if (!strictNativeErr.ok) {
    assert.equal(strictNativeErr.error.code, "nativeUnavailable");
  }

  const copyResp = await router.handleRuntimeMessage({
    type: "clipboard:copy",
    text: "copied-secret-value",
    clearAfterSeconds: 20,
    isSensitive: true,
  });
  assert.equal(copyResp.ok, true);
  assert.deepEqual(copiedTexts, ["copied-secret-value"]);
  assert.ok(alarms.created.some((a) => a.name === "rc.clipboard-clear"));

  await router.handleAlarm("rc.clipboard-clear");
  assert.equal(clearCount, 1);

  await router.handleRuntimeMessage({
    type: "vault:updateSettings",
    settings: { transportPreference: "auto", lockTimeoutMinutes: 10 },
  });
  nativeReachable = true;
  nativeStatusValue = "signedOut";
  const autoSignedOutStatus = await router.handleRuntimeMessage({ type: "vault:getStatus" });
  assert.equal(autoSignedOutStatus.ok, true);
  if (autoSignedOutStatus.ok) {
    assert.equal(autoSignedOutStatus.result.transport, "native");
    assert.equal(autoSignedOutStatus.result.status, "signedOut");
  }

  nativeReachable = false;
  const bioErr = await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" });
  assert.equal(bioErr.ok, false);
  if (!bioErr.ok) {
    assert.equal(bioErr.error.code, "biometricsUnavailable");
  }

  const badMsg = await router.handleRuntimeMessage(null);
  assert.equal(badMsg.ok, false);
  if (!badMsg.ok) {
    assert.equal(badMsg.error.code, "invalidRequest");
  }

  const touchResp = await router.handleRuntimeMessage({ type: "vault:touchActivity" });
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
  });

  const listRes = await router.handleRuntimeMessage({
    type: "vault:listPasskeysForRp",
    rpId: "github.com",
    allowCredentialIds: ["Y3JlZC0x"],
  });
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
  });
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
  });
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
