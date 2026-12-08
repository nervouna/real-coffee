import assert from "node:assert/strict";
import test from "node:test";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import type { NativeClient } from "../src/bridge/nativeClient.ts";
import type { SignInResult, VaultStatus } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea } from "./testHelpers.ts";

const EXT_ID = "extensionidextensionidextension";

function unlockedStatus(transport: "native" | "wasm"): VaultStatus {
  return {
    status: "unlocked",
    transport,
    nativeAvailable: false,
    email: "a@example.com",
    baseUrl: "https://vault.example.com",
    canUnlockWithBiometrics: false,
    lastSyncAt: null,
    version: null,
  };
}

async function makeRouter(options: {
  transport: "wasm" | "native";
  signInResult?: SignInResult;
  syncError?: Error;
}) {
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  await settingsStore.save({ transportPreference: options.transport });
  const calls: string[] = [];
  const standalone = {
    signIn: async () => {
      calls.push("signIn");
      return (
        options.signInResult ?? {
          status: "unlocked",
          vaultStatus: unlockedStatus("wasm"),
        }
      );
    },
    unlockWithPassword: async () => {
      calls.push("unlock");
      return unlockedStatus("wasm");
    },
    sync: async () => {
      calls.push("sync");
      if (options.syncError) {
        throw options.syncError;
      }
      return { ciphers: 1, folders: 0, collections: 0, syncedAtMs: 1, lastSyncAt: null };
    },
  };
  const native = {
    onHostEvent: () => () => {},
    unlockWithPassword: async () => {
      calls.push("nativeUnlock");
      return { status: "unlocked" };
    },
  };
  const router = new VaultRouter({
    nativeClient: native as unknown as NativeClient,
    standaloneVault: standalone as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    runtimeIdentity: { id: EXT_ID, baseUrl: `chrome-extension://${EXT_ID}/` },
  });
  return { router, calls };
}

function captureConsole(t: test.TestContext): unknown[][] {
  const logged: unknown[][] = [];
  for (const method of ["log", "info", "warn", "error", "debug"] as const) {
    t.mock.method(console, method, (...args: unknown[]) => {
      logged.push(args);
    });
  }
  return logged;
}

test("standalone sign-in that unlocks syncs exactly once, after sign-in", async () => {
  const { router, calls } = await makeRouter({ transport: "wasm" });
  const result = await router.signIn("https://vault.example.com", "a@example.com", "pw");
  assert.equal(result.status, "unlocked");
  assert.deepEqual(calls, ["signIn", "sync"]);
});

test("sign-in that needs two-factor does not sync", async () => {
  const { router, calls } = await makeRouter({
    transport: "wasm",
    signInResult: {
      status: "twoFactorRequired",
      challenge: {
        providers: [0],
        providerData: {},
        error: null,
        errorDescription: null,
        supportsTotp: true,
      },
    },
  });
  const result = await router.signIn("https://vault.example.com", "a@example.com", "pw");
  assert.equal(result.status, "twoFactorRequired");
  assert.deepEqual(calls, ["signIn"]);
});

test("standalone password unlock syncs exactly once, after unlock", async () => {
  const { router, calls } = await makeRouter({ transport: "wasm" });
  const status = await router.unlockWithPassword("pw");
  assert.equal(status.status, "unlocked");
  assert.deepEqual(calls, ["unlock", "sync"]);
});

test("native password unlock does not call the standalone sync", async () => {
  const { router, calls } = await makeRouter({ transport: "native" });
  const status = await router.unlockWithPassword("pw");
  assert.equal(status.transport, "native");
  assert.deepEqual(calls, ["nativeUnlock"]);
});

test("a rejected sync leaves sign-in unlocked and the error unlogged", async (t) => {
  const logged = captureConsole(t);
  const { router, calls } = await makeRouter({
    transport: "wasm",
    syncError: new Error("secret-vault-detail"),
  });
  const result = await router.signIn("https://vault.example.com", "a@example.com", "pw");
  assert.equal(result.status, "unlocked");
  assert.deepEqual(calls, ["signIn", "sync"]);
  assert.deepEqual(logged, []);
});

test("a rejected sync leaves password unlock unlocked and the error unlogged", async (t) => {
  const logged = captureConsole(t);
  const { router, calls } = await makeRouter({
    transport: "wasm",
    syncError: new Error("secret-vault-detail"),
  });
  const status = await router.unlockWithPassword("pw");
  assert.equal(status.status, "unlocked");
  assert.deepEqual(calls, ["unlock", "sync"]);
  assert.deepEqual(logged, []);
});
