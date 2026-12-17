import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { IDLE_LOCK_ALARM, VaultRouter } from "../src/background/vaultRouter.ts";
import type { RuntimeRequest, RuntimeResponse } from "../src/shared/messages.ts";
import { VaultError, type VaultItem } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";
import {
  FAKE_HOST_MASTER_PASSWORD,
  FakeHostError,
  FakeNativeHostFactory,
  flushMicrotasks,
  type NativeFrame,
} from "./fakeNativeHost.ts";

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
const documentOf = (tabId: number, frameId: number) => `doc-${tabId}-${frameId}`;
const contentFrame = (tabId: number, frameId: number) => ({ ...page, frameId, tab: { id: tabId }, documentId: documentOf(tabId, frameId) });
const contentPage = contentFrame(5, 0);
const repromptWindow = { id: EXT_ID, url: `${EXT_BASE}reprompt.html?ceremony=x` };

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

function nativeRouterFixture(
  options: {
    touchId?: "clears" | "cancelled" | "unavailable";
    withOpener?: boolean;
    hostError?: (frame: NativeFrame) => FakeHostError | undefined;
    duringVerify?: () => void;
  } = {},
) {
  const items = [loginItem("plain", null), loginItem("guarded", 1)];
  const touchId = options.touchId ?? "clears";
  const signed: string[] = [];
  const opened: string[] = [];
  const closed: number[] = [];
  const lookups: Array<[number, number]> = [];
  let lookup = async (tabId: number, frameId: number): Promise<string | null> => documentOf(tabId, frameId);
  const failIfForced = (frame: NativeFrame): void => {
    const forced = options.hostError?.(frame);
    if (forced) {
      throw forced;
    }
  };
  const cleared = (frame: NativeFrame, itemId: unknown): VaultItem => {
    failIfForced(frame);
    const item = items.find((entry) => entry.id === itemId);
    if (!item) {
      throw new FakeHostError("notFound", "Vault item not found.");
    }
    if ((item.reprompt ?? 0) === 0) {
      return item;
    }
    const masterPassword = frame.params?.masterPassword;
    if (masterPassword !== undefined) {
      if (frame.params?.biometricReprompt !== undefined) {
        throw new FakeHostError("invalidRequest", "Choose one reprompt clearance.");
      }
      if (masterPassword !== FAKE_HOST_MASTER_PASSWORD) {
        throw new FakeHostError("authFailed", "Invalid master password");
      }
      return item;
    }
    if (frame.params?.biometricReprompt === true && touchId === "unavailable") {
      throw new FakeHostError("biometricsUnavailable", "Touch ID is not available.");
    }
    if (frame.params?.biometricReprompt !== true || touchId !== "clears") {
      throw new FakeHostError("repromptRequired", "This item requires the master password.");
    }
    return item;
  };
  const hosts = new FakeNativeHostFactory({
    initialStatus: "locked",
    items,
    handlers: {
      verifyMasterPassword: (frame) => {
        options.duringVerify?.();
        if (frame.params?.masterPassword !== FAKE_HOST_MASTER_PASSWORD) {
          throw new FakeHostError("authFailed", "Invalid master password");
        }
        return { verified: true };
      },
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
        failIfForced(frame);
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
        if (name !== "lock") {
          standaloneCalls.push(String(name));
        }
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
    currentDocumentId: (tabId: number, frameId: number) => {
      lookups.push([tabId, frameId]);
      return lookup(tabId, frameId);
    },
    repromptOpener:
      options.withOpener === false
        ? undefined
        : {
            async open(ceremonyId: string) {
              opened.push(ceremonyId);
              return 100 + opened.length;
            },
            async close(windowId: number) {
              closed.push(windowId);
            },
          },
  });
  const passkeyFrames = () =>
    hosts.frames.filter((frame) => frame.method.startsWith("passkey_")).map((frame) => ({
      method: frame.method,
      params: frame.params ?? {},
    }));
  const clearanceFrames = () =>
    hosts.frames
      .filter((frame) => ["passkey_assert", "passkey_create", "verifyMasterPassword"].includes(frame.method))
      .map((frame) => ({
        method: frame.method,
        masterPassword: frame.params !== undefined && "masterPassword" in frame.params,
        biometricReprompt: frame.params !== undefined && "biometricReprompt" in frame.params,
      }));
  return {
    router,
    hosts,
    signed,
    standaloneCalls,
    passkeyFrames,
    clearanceFrames,
    opened,
    closed,
    lookups,
    setLookup(next: (tabId: number, frameId: number) => Promise<string | null>) {
      lookup = next;
    },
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
  const ctx = nativeRouterFixture({ touchId: "cancelled" });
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

type Box = { response: RuntimeResponse | null };

function pending(promise: Promise<RuntimeResponse>): Box {
  const box: Box = { response: null };
  void promise.then((response) => {
    box.response = response;
  });
  return box;
}

const settle = () => flushMicrotasks(20);

const submission = (ceremonyId: unknown, masterPassword: string) =>
  ({ type: "vault:submitRepromptVerification", ceremonyId, masterPassword }) as RuntimeRequest;

const WRONG = "fake-wrong-master-password";

const fallbackRequests: Array<[string, RuntimeRequest, string]> = [
  ["assert by itemId", assertion({ itemId: "guarded" }), "passkey_assert"],
  ["assert by credentialId", assertion({ credentialId: credentialIdOf("guarded") }), "passkey_assert"],
  ["create onto target", creation({ targetItemId: "guarded" }), "passkey_create"],
];

const passwordPasskeyFrames = (ctx: ReturnType<typeof nativeRouterFixture>) =>
  ctx.clearanceFrames().filter((frame) => frame.method !== "verifyMasterPassword" && frame.masterPassword);

test("a Touch ID the host cannot run opens the master-password window and resends once with the host-verified password", async () => {
  for (const [label, message, method] of fallbackRequests) {
    const ctx = nativeRouterFixture({ touchId: "unavailable" });
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
    await settle();
    assert.equal(ctx.opened.length, 1, label);
    assert.equal(box.response === null, true, label);
    const described = await ctx.router.handleRuntimeMessage(
      { type: "vault:describeRepromptCeremony", ceremonyId: ctx.opened[0] } as RuntimeRequest,
      repromptWindow,
    );
    assert.deepEqual(described, { ok: true, result: { origin: page.origin, itemName: "Item guarded" } }, label);
    assert.equal(ctx.hosts.frames.filter((frame) => frame.method === "getItem").length, 1, label);

    const right = await ctx.router.handleRuntimeMessage(
      submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD),
      repromptWindow,
    );
    assert.deepEqual(right, { ok: true, result: { verified: true } }, label);
    await settle();
    assert.equal(box.response?.ok, true, label);
    if (box.response?.ok) {
      assert.equal((box.response.result as { itemId: string }).itemId, "guarded", label);
    }
    assert.deepEqual(
      ctx.clearanceFrames(),
      [
        { method, masterPassword: false, biometricReprompt: true },
        { method: "verifyMasterPassword", masterPassword: true, biometricReprompt: false },
        { method, masterPassword: true, biometricReprompt: false },
      ],
      label,
    );
    assert.deepEqual(ctx.signed, ["guarded"], label);
    assert.deepEqual(ctx.closed, [101], label);
    assert.deepEqual(ctx.lookups, [[5, 0], [5, 0]], label);
    assert.equal(JSON.stringify(box.response).includes(FAKE_HOST_MASTER_PASSWORD), false, label);
  }
});

test("a wrong master password keeps the window open and sends no passkey frame with a password until the right one", async () => {
  for (const [label, message, method] of fallbackRequests) {
    const ctx = nativeRouterFixture({ touchId: "unavailable" });
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
    await settle();
    const wrong = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], WRONG), repromptWindow);
    assert.equal(wrong.ok, false, label);
    if (!wrong.ok) {
      assert.equal(wrong.error.code, "authFailed", label);
    }
    assert.equal(JSON.stringify(wrong).includes(WRONG), false, label);
    await settle();
    assert.equal(box.response === null, true, label);
    assert.deepEqual(ctx.closed, [], label);
    assert.deepEqual(passwordPasskeyFrames(ctx), [], label);

    const right = await ctx.router.handleRuntimeMessage(
      submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD),
      repromptWindow,
    );
    assert.equal(right.ok, true, label);
    await settle();
    assert.equal(box.response?.ok, true, label);
    assert.deepEqual(
      ctx.clearanceFrames(),
      [
        { method, masterPassword: false, biometricReprompt: true },
        { method: "verifyMasterPassword", masterPassword: true, biometricReprompt: false },
        { method: "verifyMasterPassword", masterPassword: true, biometricReprompt: false },
        { method, masterPassword: true, biometricReprompt: false },
      ],
      label,
    );
    assert.equal(ctx.opened.length, 1, label);
  }
});

test("closing the window, locking or a changed caller document ends the fallback with repromptRequired and no password-carrying passkey frame", async () => {
  type Ctx = ReturnType<typeof nativeRouterFixture>;
  const changed = async () => "doc-other";
  const submitRight = async (ctx: Ctx) => {
    await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD), repromptWindow);
  };
  const cases: Array<[string, { before?: (ctx: Ctx) => void; during?: (ctx: Ctx) => Promise<void> }, boolean]> = [
    ["window closed", { during: async (ctx) => ctx.router.repromptGate?.windowClosed(101) }, true],
    [
      "explicit lock",
      {
        during: async (ctx) => {
          const res = await ctx.router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
          assert.equal(res.ok, true);
        },
      },
      true,
    ],
    ["idle lock", { during: async (ctx) => ctx.router.handleAlarm(IDLE_LOCK_ALARM) }, true],
    ["desktop lock pushed by the host", { during: async (ctx) => ctx.hosts.current.pushLocked() }, true],
    ["host disconnected", { during: async (ctx) => ctx.hosts.current.port.exit() }, true],
    ["frame navigated", { during: async (ctx) => ctx.router.repromptGate?.frameNavigated(5, 0) }, true],
    [
      "document gone before the window",
      { before: (ctx) => ctx.setLookup(async () => null) },
      false,
    ],
    [
      "document changed while the window was open, then the right password",
      {
        during: async (ctx) => {
          ctx.setLookup(changed);
          await submitRight(ctx);
        },
      },
      true,
    ],
  ];
  for (const [label, message] of fallbackRequests) {
    for (const [caseLabel, steps, windowOpens] of cases) {
      const where = `${label}: ${caseLabel}`;
      const ctx = nativeRouterFixture({ touchId: "unavailable" });
      await ctx.ready();
      steps.before?.(ctx);
      const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
      await settle();
      assert.equal(ctx.opened.length, windowOpens ? 1 : 0, where);
      await steps.during?.(ctx);
      await settle();
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      if (windowOpens) {
        assert.deepEqual(ctx.closed, [101], where);
        const late = await ctx.router.handleRuntimeMessage(
          submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD),
          repromptWindow,
        );
        assert.equal(late.ok, false, where);
        await settle();
      }
      assert.deepEqual(passwordPasskeyFrames(ctx), [], where);
      assert.deepEqual(ctx.signed, [], where);
    }
  }

  for (const [label, message] of fallbackRequests) {
    let ctx: Ctx | null = null;
    ctx = nativeRouterFixture({ touchId: "unavailable", duringVerify: () => ctx?.hosts.current.pushLocked() });
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
    await settle();
    const right = await ctx.router.handleRuntimeMessage(
      submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD),
      repromptWindow,
    );
    assert.equal(right.ok, false, label);
    await settle();
    assert.equal(box.response?.ok, false, label);
    if (box.response && !box.response.ok) {
      assert.equal(box.response.error.code, "repromptRequired", label);
    }
    assert.deepEqual(ctx.closed, [101], label);
    assert.deepEqual(passwordPasskeyFrames(ctx), [], label);
    assert.deepEqual(ctx.signed, [], label);
  }

  for (const [label, message] of fallbackRequests) {
    let ctx: Ctx | null = null;
    ctx = nativeRouterFixture({ touchId: "unavailable", duringVerify: () => ctx?.setLookup(changed) });
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
    await settle();
    const right = await ctx.router.handleRuntimeMessage(
      submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD),
      repromptWindow,
    );
    assert.equal(right.ok, true, label);
    await settle();
    assert.equal(box.response?.ok, false, label);
    if (box.response && !box.response.ok) {
      assert.equal(box.response.error.code, "repromptRequired", label);
    }
    assert.deepEqual(passwordPasskeyFrames(ctx), [], label);
    assert.deepEqual(ctx.signed, [], label);
  }
});

test("a desktop lock while the caller document is checked, before the window or before the resend, sends no password-carrying passkey frame", async () => {
  for (const [label, message] of fallbackRequests) {
    for (const lockOnLookup of [1, 2]) {
      const where = `${label}: lock on lookup ${lockOnLookup}`;
      const ctx = nativeRouterFixture({ touchId: "unavailable" });
      await ctx.ready();
      let lookups = 0;
      ctx.setLookup(async (tabId, frameId) => {
        lookups += 1;
        if (lookups === lockOnLookup) {
          ctx.hosts.current.pushLocked();
        }
        return documentOf(tabId, frameId);
      });
      const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
      await settle();
      if (lockOnLookup === 2) {
        await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD), repromptWindow);
        await settle();
      }
      assert.equal(ctx.opened.length, lockOnLookup === 1 ? 0 : 1, where);
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      assert.deepEqual(passwordPasskeyFrames(ctx), [], where);
      assert.deepEqual(ctx.signed, [], where);
    }
  }
});

test("a verified password resends only the request of the caller whose ceremony resolved", async () => {
  const ctx = nativeRouterFixture({ touchId: "unavailable" });
  await ctx.ready();
  const first = pending(ctx.router.handleRuntimeMessage(assertion({ itemId: "guarded" }), contentFrame(5, 0)));
  await settle();
  const second = pending(ctx.router.handleRuntimeMessage(creation({ targetItemId: "guarded" }), contentFrame(6, 0)));
  await settle();
  assert.equal(ctx.opened.length, 2);
  await ctx.router.handleRuntimeMessage(submission(ctx.opened[1], FAKE_HOST_MASTER_PASSWORD), repromptWindow);
  await settle();
  assert.equal(first.response === null, true);
  assert.equal(second.response?.ok, true);
  assert.deepEqual(passwordPasskeyFrames(ctx), [
    { method: "passkey_create", masterPassword: true, biometricReprompt: false },
  ]);
  ctx.router.repromptGate?.tabRemoved(5);
  await settle();
  assert.equal(first.response?.ok, false);
  assert.equal(passwordPasskeyFrames(ctx).length, 1);
});

test("no window opens and the host error reaches the caller unchanged outside the Touch ID fallback", async () => {
  type Ctx = ReturnType<typeof nativeRouterFixture>;
  const check = async (where: string, ctx: Ctx, message: RuntimeRequest, sender: object, code: string) => {
    await ctx.ready();
    const res = await ctx.router.handleRuntimeMessage(message, sender as typeof page);
    assert.equal(res.ok, false, where);
    if (!res.ok) {
      assert.equal(res.error.code, code, where);
    }
    assert.deepEqual(ctx.opened, [], where);
    assert.equal(ctx.clearanceFrames().some((frame) => frame.masterPassword), false, where);
  };
  for (const [label, message] of fallbackRequests) {
    await check(
      `${label}: Touch ID cancelled`,
      nativeRouterFixture({ touchId: "cancelled" }),
      message,
      contentPage,
      "repromptRequired",
    );
    await check(
      `${label}: other host error`,
      nativeRouterFixture({
        hostError: (frame) =>
          frame.params?.biometricReprompt === true ? new FakeHostError("biometricsCancelled", "x") : undefined,
      }),
      message,
      contentPage,
      "biometricsCancelled",
    );
    await check(
      `${label}: extension page caller`,
      nativeRouterFixture({ touchId: "unavailable" }),
      message,
      popupSender,
      "biometricsUnavailable",
    );
    await check(
      `${label}: no gate`,
      nativeRouterFixture({ touchId: "unavailable", withOpener: false }),
      message,
      contentPage,
      "biometricsUnavailable",
    );
  }
  for (const message of [
    assertion({ itemId: "plain" }),
    assertion({ credentialId: credentialIdOf("plain") }),
    creation({ targetItemId: "plain" }),
    creation({}),
  ]) {
    await check(
      `plain: ${JSON.stringify(message)}`,
      nativeRouterFixture({
        touchId: "unavailable",
        hostError: () => new FakeHostError("biometricsUnavailable", "Touch ID is not available."),
      }),
      message,
      contentPage,
      "biometricsUnavailable",
    );
  }
});

test("a failed resend propagates its error, without the password and without a second ceremony", async () => {
  const resendFailures: Array<[string, string, string]> = [
    ["biometricsUnavailable again", "biometricsUnavailable", "Touch ID is not available."],
    ["host error echoing the password", "internalError", `rejected ${FAKE_HOST_MASTER_PASSWORD}`],
  ];
  for (const [label, message, method] of fallbackRequests) {
    for (const [failure, code, hostMessage] of resendFailures) {
      const where = `${label}: ${failure}`;
      const ctx = nativeRouterFixture({
        touchId: "unavailable",
        hostError: (frame) =>
          frame.params?.masterPassword !== undefined ? new FakeHostError(code, hostMessage) : undefined,
      });
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, contentPage));
      await settle();
      await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], FAKE_HOST_MASTER_PASSWORD), repromptWindow);
      await settle();
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, code, where);
      }
      assert.equal(JSON.stringify(box.response).includes(FAKE_HOST_MASTER_PASSWORD), false, where);
      assert.equal(ctx.opened.length, 1, where);
      assert.deepEqual(passwordPasskeyFrames(ctx), [{ method, masterPassword: true, biometricReprompt: false }], where);
      assert.deepEqual(ctx.signed, [], where);
    }
  }
});
