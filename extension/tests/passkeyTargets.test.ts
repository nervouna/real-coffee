import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import { VaultError, type VaultItemSummary } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";

const EXT_ID = "extensionidextensionidextension";
const page = {
  id: EXT_ID,
  url: "https://github.com/login",
  origin: "https://github.com",
  frameId: 0,
  tab: { id: 5 },
};

function summary(id: string, overrides: Partial<VaultItemSummary> = {}): VaultItemSummary {
  return {
    id,
    name: `Item ${id}`,
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username: "alice",
    subtitle: "alice",
    uris: [{ uri: "https://github.com/login", matchType: null }],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["domainContext"],
    ...overrides,
  };
}

function siteItems(): VaultItemSummary[] {
  return [
    summary("plain"),
    summary("guarded", { reprompt: 1 }),
    summary("note", { cipherType: "secureNote" }),
    summary("api", { isApiCredential: true }),
    summary("other-domain", { domainMatched: false }),
    summary("guarded-other-domain", { reprompt: 1, domainMatched: false }),
    summary("guarded-api", { reprompt: 1, isApiCredential: true }),
  ];
}

type PingStep = "unlocked" | "signedOut" | "gone";

function fixture(options: {
  transportPreference: "auto" | "wasm" | "native";
  pings?: PingStep[];
  standaloneSignedIn?: boolean;
  withOpener?: boolean;
}) {
  const calls: string[] = [];
  const pings: string[] = [];
  const pingScript = options.pings ?? ["unlocked"];
  const holder = (side: "native" | "standalone") => ({
    withUserActivity() {
      return this;
    },
    onHostEvent() {
      return () => {};
    },
    async ping() {
      const step = pingScript[Math.min(pings.length, pingScript.length - 1)] ?? "gone";
      pings.push(step);
      if (step === "gone") {
        throw new VaultError("nativeUnavailable", "host is gone");
      }
      return { status: step };
    },
    async getStatus() {
      return { status: options.standaloneSignedIn === false ? "signedOut" : "unlocked" };
    },
    async isAvailable() {
      return true;
    },
    async listItemsForUri(uri: string) {
      calls.push(`${side}.listItemsForUri:${uri}`);
      return structuredClone(siteItems());
    },
  });
  const native = holder("native");
  const standalone = holder("standalone");
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  const router = new VaultRouter({
    nativeClient: native as unknown as NativeClient,
    standaloneVault: standalone as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms: new MockAlarms(),
    runtimeIdentity: { id: EXT_ID, baseUrl: `chrome-extension://${EXT_ID}/` },
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: page.url }],
    getActiveTabId: async () => 5,
    repromptOpener: options.withOpener
      ? {
          async open() {
            throw new Error("listing must not open a window");
          },
          async close() {},
        }
      : undefined,
  });
  return {
    router,
    calls,
    pings,
    async targets(sender: typeof page = page, uri = "https://github.com") {
      await settingsStore.save({ transportPreference: options.transportPreference });
      return router.handleRuntimeMessage(
        { type: "vault:listPasskeyTargets", uri } as unknown as RuntimeRequest,
        sender,
      );
    },
  };
}

function ids(res: { ok: boolean; result?: unknown }): string[] {
  assert.equal(res.ok, true);
  return (res.result as unknown as { items: VaultItemSummary[] }).items.map((item) => item.id);
}

test("on the native route passkey targets are the site's plain and reprompt logins only", async () => {
  for (const transportPreference of ["native", "auto"] as const) {
    const ctx = fixture({ transportPreference });
    const res = await ctx.targets();
    assert.deepEqual(ids(res), ["plain", "guarded"], transportPreference);
    assert.deepEqual(ctx.calls, ["native.listItemsForUri:https://github.com/login"], transportPreference);
  }
});

test("on the standalone route no reprompt login is a passkey target", async () => {
  const wasm = fixture({ transportPreference: "wasm" });
  assert.deepEqual(ids(await wasm.targets()), ["plain"]);
  assert.deepEqual(wasm.calls, ["standalone.listItemsForUri:https://github.com/login"]);

  const absent = fixture({ transportPreference: "auto", pings: ["gone"] });
  assert.deepEqual(ids(await absent.targets()), ["plain"]);
  assert.deepEqual(absent.calls, ["standalone.listItemsForUri:https://github.com/login"]);

  const signedOutHost = fixture({ transportPreference: "auto", pings: ["signedOut"] });
  assert.deepEqual(ids(await signedOutHost.targets()), ["plain"]);
});

test("the route is resolved once per request, so a host that changes between pings never mixes the two lists", async () => {
  const goneAfter = fixture({ transportPreference: "auto", pings: ["unlocked", "gone"] });
  assert.deepEqual(ids(await goneAfter.targets()), ["plain", "guarded"]);
  assert.deepEqual(goneAfter.pings, ["unlocked"]);
  assert.deepEqual(goneAfter.calls, ["native.listItemsForUri:https://github.com/login"]);

  const appearsAfter = fixture({ transportPreference: "auto", pings: ["gone", "unlocked"] });
  assert.deepEqual(ids(await appearsAfter.targets()), ["plain"]);
  assert.deepEqual(appearsAfter.pings, ["gone"]);
  assert.deepEqual(appearsAfter.calls, ["standalone.listItemsForUri:https://github.com/login"]);
});

test("passkey targets carry summaries without a subtitle and a uri of another origin is refused", async () => {
  const ctx = fixture({ transportPreference: "native" });
  const res = await ctx.targets();
  assert.equal(res.ok, true);
  for (const item of (res.result as unknown as { items: Array<Record<string, unknown>> }).items) {
    assert.equal("subtitle" in item, false);
  }

  const mismatch = await ctx.targets(page, "https://bank.example/login");
  assert.equal(mismatch.ok, false);
  if (!mismatch.ok) {
    assert.equal(mismatch.error.code, "forbidden");
  }
  assert.equal(ctx.calls.length, 1);

  const popup = await ctx.router.handleRuntimeMessage(
    { type: "vault:listPasskeyTargets", uri: "https://github.com" },
    { id: EXT_ID, url: `chrome-extension://${EXT_ID}/popup.html` },
  );
  assert.equal(popup.ok, false);
});

test("on the standalone route with a master-password window the site's reprompt login is a passkey target too", async () => {
  for (const [transportPreference, pings] of [
    ["wasm", ["unlocked"]],
    ["auto", ["gone"]],
  ] as const) {
    const ctx = fixture({ transportPreference, pings: [...pings], withOpener: true });
    assert.ok(ctx.router.repromptGate, transportPreference);
    assert.deepEqual(ids(await ctx.targets()), ["plain", "guarded"], transportPreference);
    assert.deepEqual(ctx.calls, ["standalone.listItemsForUri:https://github.com/login"], transportPreference);
  }
  const native = fixture({ transportPreference: "native", withOpener: true });
  assert.deepEqual(ids(await native.targets()), ["plain", "guarded"]);
  assert.deepEqual(native.calls, ["native.listItemsForUri:https://github.com/login"]);
});
