import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import type { RuntimeRequest } from "../src/shared/messages.ts";
import { VaultError, type VaultItem } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";
import { FakeHostError, FakeNativeHostFactory, type NativeFrame } from "./fakeNativeHost.ts";

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;
const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };
const page = {
  id: EXT_ID,
  url: "https://github.com/login",
  origin: "https://github.com",
  frameId: 0,
  tab: { id: 5 },
};

function credentialIdOf(itemId: string): string {
  return Buffer.from(itemId).toString("base64url");
}

function loginItem(id: string, reprompt: number | null): VaultItem {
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
      username: "alice",
      password: `pw-${id}`,
      totp: null,
      uris: [{ uri: "https://github.com/login", matchType: null }],
      fido2Credentials: [],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

function passkeySummary(item: VaultItem) {
  return {
    itemId: item.id,
    itemName: item.name,
    username: "alice",
    credentialId: credentialIdOf(item.id),
    vaultCredentialId: null,
    rpId: "github.com",
    rpName: null,
    userName: null,
    userDisplayName: null,
    creationDate: null,
    discoverable: true,
    credentialIndex: 0,
  };
}

function nativeRouterFixture(options: { touchIdClears?: boolean } = {}) {
  const items = [loginItem("plain", null), loginItem("guarded", 1)];
  const touchIdClears = options.touchIdClears ?? true;
  const signed: string[] = [];
  const cleared = (frame: NativeFrame, itemId: unknown): VaultItem => {
    const item = items.find((entry) => entry.id === itemId);
    if (!item) {
      throw new FakeHostError("notFound", "Vault item not found.");
    }
    if ((item.reprompt ?? 0) !== 0 && (frame.params?.biometricReprompt !== true || !touchIdClears)) {
      throw new FakeHostError("repromptRequired", "This item requires the master password.");
    }
    return item;
  };
  const hosts = new FakeNativeHostFactory({
    initialStatus: "locked",
    items,
    handlers: {
      passkey_list: (frame) => {
        const allow = frame.params?.allowCredentialIds as string[] | undefined;
        return {
          passkeys: items
            .filter((item) => (item.reprompt ?? 0) === 0 || frame.params?.includeReprompt === true)
            .map(passkeySummary)
            .filter((entry) => !allow || allow.includes(entry.credentialId)),
        };
      },
      passkey_assert: (frame) => {
        const item = cleared(frame, frame.params?.itemId);
        signed.push(item.id);
        return { itemId: item.id, itemName: item.name, signature: "c2ln" };
      },
      passkey_create: (frame) => {
        const target = frame.params?.targetItemId;
        if (target !== undefined && target !== null) {
          cleared(frame, target);
        }
        const itemId = typeof target === "string" ? target : "new-item";
        signed.push(itemId);
        return { itemId, itemName: itemId, algorithm: -7 };
      },
    },
  });
  const nativeClient = new NativeClient({ connectNative: hosts.connect });
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  const standaloneCalls: string[] = [];
  const standalone = new Proxy(
    {},
    {
      get: (_target, name) => async () => {
        standaloneCalls.push(String(name));
        throw new VaultError("notSignedIn", "standalone must not be reached");
      },
    },
  );
  const router = new VaultRouter({
    nativeClient,
    standaloneVault: standalone as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms: new MockAlarms(),
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: page.url }],
    getActiveTabId: async () => 5,
  });
  const passkeyFrames = () =>
    hosts.frames.filter((frame) => frame.method.startsWith("passkey_")).map((frame) => ({
      method: frame.method,
      params: frame.params ?? {},
    }));
  return {
    router,
    hosts,
    signed,
    standaloneCalls,
    passkeyFrames,
    async ready() {
      await settingsStore.save({ transportPreference: "native" });
      await nativeClient.unlockWithBiometrics();
    },
  };
}

const assertion = (request: Record<string, unknown>) =>
  ({
    type: "vault:assertPasskey",
    request: { rpId: "github.com", challenge: "Y2hhbGxlbmdl", ...request },
  }) as RuntimeRequest;

const creation = (request: Record<string, unknown>) =>
  ({
    type: "vault:createPasskey",
    request: { rpId: "github.com", userHandle: "dQ", userName: "n", ...request },
  }) as RuntimeRequest;

const listing = (extra: Record<string, unknown> = {}) =>
  ({ type: "vault:listPasskeysForRp", rpId: "github.com", ...extra }) as RuntimeRequest;

test("native transport lists reprompt passkeys by sending includeReprompt: true", async () => {
  const ctx = nativeRouterFixture();
  await ctx.ready();
  for (const sender of [page, popupSender]) {
    const res = await ctx.router.handleRuntimeMessage(listing(), sender);
    assert.equal(res.ok, true);
    if (res.ok) {
      assert.deepEqual(
        (res.result as { passkeys: Array<{ itemId: string }> }).passkeys.map((entry) => entry.itemId),
        ["plain", "guarded"],
      );
    }
  }
  const frames = ctx.passkeyFrames();
  assert.equal(frames.length, 2);
  for (const frame of frames) {
    assert.equal(frame.method, "passkey_list");
    assert.equal(frame.params.includeReprompt, true);
    assert.equal("biometricReprompt" in frame.params, false);
  }
  assert.deepEqual(ctx.standaloneCalls, []);
});

test("native transport asks the host's Touch ID check for reprompt items and returns the host's result", async () => {
  const ctx = nativeRouterFixture();
  await ctx.ready();
  const requests: Array<[RuntimeRequest, string]> = [
    [assertion({ itemId: "guarded" }), "passkey_assert"],
    [assertion({ credentialId: credentialIdOf("guarded") }), "passkey_assert"],
    [creation({ targetItemId: "guarded" }), "passkey_create"],
  ];
  for (const sender of [page, popupSender]) {
    for (const [message, method] of requests) {
      const before = ctx.passkeyFrames().length;
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
      if (res.ok) {
        assert.equal((res.result as { itemId: string }).itemId, "guarded");
      }
      const sent = ctx.passkeyFrames().slice(before).filter((frame) => frame.method === method);
      assert.equal(sent.length, 1, JSON.stringify(message));
      assert.equal(sent[0]?.params.biometricReprompt, true, JSON.stringify(message));
    }
  }
  assert.deepEqual(ctx.signed, ["guarded", "guarded", "guarded", "guarded", "guarded", "guarded"]);
  assert.deepEqual(ctx.standaloneCalls, []);
});

test("a host refusal of the Touch ID check reaches the caller as repromptRequired", async () => {
  const ctx = nativeRouterFixture({ touchIdClears: false });
  await ctx.ready();
  for (const message of [
    assertion({ itemId: "guarded" }),
    assertion({ credentialId: credentialIdOf("guarded") }),
    creation({ targetItemId: "guarded" }),
  ]) {
    const res = await ctx.router.handleRuntimeMessage(message, page);
    assert.equal(res.ok, false, JSON.stringify(message));
    if (!res.ok) {
      assert.equal(res.error.code, "repromptRequired", JSON.stringify(message));
    }
  }
  assert.deepEqual(ctx.signed, []);
  assert.ok(
    ctx
      .passkeyFrames()
      .filter((frame) => frame.method !== "passkey_list")
      .every((frame) => frame.params.biometricReprompt === true),
  );
});

test("native transport sends no biometricReprompt for plain items or new logins", async () => {
  const ctx = nativeRouterFixture();
  await ctx.ready();
  for (const sender of [page, popupSender]) {
    for (const message of [
      assertion({ itemId: "plain" }),
      assertion({ credentialId: credentialIdOf("plain") }),
      creation({ targetItemId: "plain" }),
      creation({}),
    ]) {
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
    }
  }
  const signing = ctx.passkeyFrames().filter((frame) => frame.method !== "passkey_list");
  assert.equal(signing.length, 8);
  for (const frame of signing) {
    assert.equal("biometricReprompt" in frame.params, false, JSON.stringify(frame));
    assert.equal("includeReprompt" in frame.params, false, JSON.stringify(frame));
  }
});

test("reprompt flags in a sender's message are dropped and only the router sets them", async () => {
  const ctx = nativeRouterFixture();
  await ctx.ready();
  const smuggled = { biometricReprompt: true, includeReprompt: true };
  for (const sender of [page, popupSender]) {
    for (const message of [
      assertion({ itemId: "plain", ...smuggled }),
      assertion({ credentialId: credentialIdOf("plain"), ...smuggled }),
      creation({ targetItemId: "plain", ...smuggled }),
      creation({ ...smuggled }),
    ]) {
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
    }
    const listed = await ctx.router.handleRuntimeMessage(
      listing({ includeReprompt: false, biometricReprompt: true }),
      sender,
    );
    assert.equal(listed.ok, true);
  }
  for (const frame of ctx.passkeyFrames()) {
    assert.equal("biometricReprompt" in frame.params, false, JSON.stringify(frame));
    if (frame.method === "passkey_list") {
      assert.equal(frame.params.includeReprompt, true, JSON.stringify(frame));
    } else {
      assert.equal("includeReprompt" in frame.params, false, JSON.stringify(frame));
    }
  }

  const before = ctx.passkeyFrames().length;
  for (const sender of [page, popupSender]) {
    for (const message of [
      assertion({ itemId: "guarded", biometricReprompt: false }),
      creation({ targetItemId: "guarded", biometricReprompt: false }),
    ]) {
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
    }
  }
  const guarded = ctx.passkeyFrames().slice(before);
  assert.equal(guarded.length, 4);
  for (const frame of guarded) {
    assert.equal(frame.params.biometricReprompt, true, JSON.stringify(frame));
  }
});

test("a masterPassword in a sender's passkey request never reaches the host and the router keeps its reprompt flags", async () => {
  const ctx = nativeRouterFixture();
  await ctx.ready();
  const smuggled = { masterPassword: "x" };
  const cases: Array<[RuntimeRequest, boolean]> = [
    [assertion({ itemId: "guarded", ...smuggled }), true],
    [assertion({ credentialId: credentialIdOf("guarded"), ...smuggled }), true],
    [creation({ targetItemId: "guarded", ...smuggled }), true],
    [assertion({ itemId: "plain", ...smuggled }), false],
    [assertion({ credentialId: credentialIdOf("plain"), ...smuggled }), false],
    [creation({ targetItemId: "plain", ...smuggled }), false],
    [creation({ ...smuggled }), false],
  ];
  for (const sender of [page, popupSender]) {
    for (const [message, guarded] of cases) {
      const before = ctx.passkeyFrames().length;
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
      const signing = ctx.passkeyFrames().slice(before).filter((frame) => frame.method !== "passkey_list");
      assert.equal(signing.length, 1, JSON.stringify(message));
      const params = signing[0]?.params ?? {};
      assert.equal("masterPassword" in params, false, JSON.stringify(message));
      if (guarded) {
        assert.equal(params.biometricReprompt, true, JSON.stringify(message));
      } else {
        assert.equal("biometricReprompt" in params, false, JSON.stringify(message));
      }
    }
  }
  assert.equal(
    ctx.hosts.frames.some((frame) => JSON.stringify(frame).includes("masterPassword")),
    false,
  );
  assert.deepEqual(ctx.standaloneCalls, []);
});

type PingScript = Array<"unlocked" | "signedOut" | "gone">;

function splitRouterFixture(options: {
  transportPreference: "auto" | "wasm";
  pings: PingScript;
  nativeReprompt: number | null;
  standaloneReprompt: number | null;
}) {
  const calls: string[] = [];
  let pingIndex = 0;
  const pings: string[] = [];
  const holder = (side: "native" | "standalone", reprompt: number | null) => {
    const item = loginItem("target", reprompt);
    return {
      withUserActivity() {
        return this;
      },
      onHostEvent() {
        return () => {};
      },
      async ping() {
        const step = options.pings[Math.min(pingIndex, options.pings.length - 1)] ?? "gone";
        pingIndex += 1;
        pings.push(step);
        if (step === "gone") {
          throw new VaultError("nativeUnavailable", "host is gone");
        }
        return { status: step };
      },
      async getStatus() {
        calls.push(`${side}.getStatus`);
        return { status: "unlocked" };
      },
      async getItem(id: string) {
        calls.push(`${side}.getItem`);
        if (id !== item.id) {
          throw new VaultError("notFound", "missing");
        }
        return structuredClone(item);
      },
      async listPasskeysForRp() {
        calls.push(`${side}.listPasskeysForRp`);
        return [passkeySummary(item)];
      },
      async assertPasskey(request: { itemId?: string; biometricReprompt?: boolean }) {
        calls.push(`${side}.assertPasskey`);
        return { itemId: request.itemId ?? "target" };
      },
      async createPasskey(request: { targetItemId?: string }) {
        calls.push(`${side}.createPasskey`);
        return { itemId: request.targetItemId ?? "new-item" };
      },
    };
  };
  const native = holder("native", options.nativeReprompt);
  const standalone = holder("standalone", options.standaloneReprompt);
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  const router = new VaultRouter({
    nativeClient: native as unknown as NativeClient,
    standaloneVault: standalone as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms: new MockAlarms(),
    runtimeIdentity: { id: EXT_ID, baseUrl: EXT_BASE },
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: page.url }],
    getActiveTabId: async () => 5,
  });
  return {
    router,
    calls,
    pings,
    async ready() {
      await settingsStore.save({ transportPreference: options.transportPreference });
    },
  };
}

const splitRequests: Array<[string, RuntimeRequest]> = [
  ["assert by itemId", assertion({ itemId: "target" })],
  ["assert by credentialId", assertion({ credentialId: credentialIdOf("target") })],
  ["create onto target", creation({ targetItemId: "target" })],
];

test("standalone transport refuses reprompt items before the standalone vault signs or creates", async () => {
  for (const [label, message] of splitRequests) {
    for (const sender of [page, popupSender]) {
      const ctx = splitRouterFixture({
        transportPreference: "wasm",
        pings: ["unlocked"],
        nativeReprompt: null,
        standaloneReprompt: 1,
      });
      await ctx.ready();
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, false, label);
      if (!res.ok) {
        assert.equal(res.error.code, "repromptRequired", label);
      }
      assert.equal(ctx.calls.includes("standalone.assertPasskey"), false, label);
      assert.equal(ctx.calls.includes("standalone.createPasskey"), false, label);
      assert.deepEqual(
        ctx.calls.filter((call) => call.startsWith("native.")),
        [],
        label,
      );
    }
  }
});

test("one route per request: a host that changes between pings never mixes the native check with a standalone signature", async () => {
  const scripts: Array<[string, PingScript]> = [
    ["host gone from the second ping", ["unlocked", "gone"]],
    ["host gone from the third ping", ["unlocked", "unlocked", "gone"]],
    ["host signed out from the second ping", ["unlocked", "signedOut"]],
    ["host signed out from the third ping", ["unlocked", "unlocked", "signedOut"]],
  ];
  for (const [scenario, pings] of scripts) {
    for (const [label, message] of splitRequests) {
      const ctx = splitRouterFixture({
        transportPreference: "auto",
        pings,
        nativeReprompt: null,
        standaloneReprompt: 1,
      });
      await ctx.ready();
      const res = await ctx.router.handleRuntimeMessage(message, page);
      const where = `${scenario}: ${label}`;
      assert.equal(res.ok, true, where);
      assert.deepEqual(ctx.pings, ["unlocked"], where);
      assert.deepEqual(
        ctx.calls.filter((call) => call.startsWith("standalone.")),
        [],
        where,
      );
    }
  }
});

test("one route per request: a host that appears after a standalone check still never lets the standalone vault sign a reprompt item", async () => {
  for (const [label, message] of splitRequests) {
    const ctx = splitRouterFixture({
      transportPreference: "auto",
      pings: ["gone", "unlocked"],
      nativeReprompt: 1,
      standaloneReprompt: 1,
    });
    await ctx.ready();
    const res = await ctx.router.handleRuntimeMessage(message, page);
    assert.equal(res.ok, false, label);
    if (!res.ok) {
      assert.equal(res.error.code, "repromptRequired", label);
    }
    assert.deepEqual(ctx.pings, ["gone"], label);
    assert.equal(ctx.calls.includes("standalone.assertPasskey"), false, label);
    assert.equal(ctx.calls.includes("standalone.createPasskey"), false, label);
    assert.deepEqual(
      ctx.calls.filter((call) => call.startsWith("native.")),
      [],
      label,
    );
  }
});
