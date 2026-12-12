import assert from "node:assert/strict";
import test from "node:test";
import type { NativeClient } from "../src/bridge/nativeClient.ts";
import { IDLE_LOCK_ALARM, VaultRouter } from "../src/background/vaultRouter.ts";
import { classifySender } from "../src/background/senderPolicy.ts";
import type { RuntimeRequest, RuntimeResponse } from "../src/shared/messages.ts";
import { VaultError, type VaultItem } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;
const RIGHT = "fake-right-master-password";
const WRONG = "fake-wrong-master-password";

const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };
const repromptWindow = { id: EXT_ID, url: `${EXT_BASE}reprompt.html?ceremony=x` };
const repromptTab = {
  id: EXT_ID,
  url: `${EXT_BASE}reprompt.html?ceremony=x`,
  origin: `chrome-extension://${EXT_ID}`,
  frameId: 0,
  tab: { id: 77 },
};
const contentFrame = (tabId: number, frameId: number) => ({
  id: EXT_ID,
  url: "https://github.com/login",
  origin: "https://github.com",
  frameId,
  tab: { id: tabId },
});
const page = contentFrame(5, 0);

const flush = () => new Promise<void>((resolve) => setImmediate(resolve));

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

function routerFixture(
  options: { withOpener?: boolean; verify?: (masterPassword: string) => Promise<void> } = {},
) {
  const items = [loginItem("plain", null), loginItem("guarded", 1)];
  const calls: Array<{ name: string; args: unknown[] }> = [];
  const signed: string[] = [];
  const opened: string[] = [];
  const closed: number[] = [];
  const verify =
    options.verify ??
    (async (masterPassword: string) => {
      if (masterPassword !== RIGHT) {
        throw new VaultError("authFailed", "Master password is incorrect");
      }
    });
  const standalone = {
    async getStatus() {
      calls.push({ name: "getStatus", args: [] });
      return { status: "unlocked" };
    },
    async getItem(id: string) {
      calls.push({ name: "getItem", args: [id] });
      const item = items.find((entry) => entry.id === id);
      if (!item) {
        throw new VaultError("notFound", "missing");
      }
      return structuredClone(item);
    },
    async verifyMasterPassword(masterPassword: string) {
      calls.push({ name: "verifyMasterPassword", args: [masterPassword] });
      await verify(masterPassword);
    },
    async assertPasskey(request: { itemId?: string }) {
      calls.push({ name: "assertPasskey", args: [request] });
      signed.push(`assert:${request.itemId}`);
      return { itemId: request.itemId };
    },
    async createPasskey(request: { targetItemId?: string }) {
      calls.push({ name: "createPasskey", args: [request] });
      signed.push(`create:${request.targetItemId}`);
      return { itemId: request.targetItemId ?? "new-item" };
    },
    async listPasskeysForRp() {
      calls.push({ name: "listPasskeysForRp", args: [] });
      return [];
    },
    async lock() {
      calls.push({ name: "lock", args: [] });
      return { status: "locked" };
    },
  };
  const native = {
    withUserActivity() {
      return this;
    },
    onHostEvent() {
      return () => {};
    },
    isConnected() {
      return false;
    },
    async isAvailable() {
      return false;
    },
  };
  let nextWindow = 100;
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
    repromptOpener:
      options.withOpener === false
        ? undefined
        : {
            async open(ceremonyId: string) {
              opened.push(ceremonyId);
              nextWindow += 1;
              return nextWindow;
            },
            async close(windowId: number) {
              closed.push(windowId);
            },
          },
  });
  const named = (name: string) => calls.filter((call) => call.name === name);
  return {
    router,
    calls,
    named,
    signed,
    opened,
    closed,
    async ready() {
      await settingsStore.save({ transportPreference: "wasm" });
    },
  };
}

const assertion = (itemId: string) =>
  ({
    type: "vault:assertPasskey",
    request: { rpId: "github.com", challenge: "Y2hhbGxlbmdl", itemId },
  }) as RuntimeRequest;

const creation = (targetItemId: string) =>
  ({
    type: "vault:createPasskey",
    request: { rpId: "github.com", userHandle: "dQ", userName: "n", targetItemId },
  }) as RuntimeRequest;

const submission = (ceremonyId: unknown, masterPassword: unknown) =>
  ({ type: "vault:submitRepromptVerification", ceremonyId, masterPassword }) as RuntimeRequest;

type Box = { response: RuntimeResponse | null };

function pending(promise: Promise<RuntimeResponse>): Box {
  const box: Box = { response: null };
  void promise.then((response) => {
    box.response = response;
  });
  return box;
}

const signingRequests: Array<[string, RuntimeRequest, string]> = [
  ["assert", assertion("guarded"), "assertPasskey"],
  ["create", creation("guarded"), "createPasskey"],
];

test("standalone assert and create onto a reprompt item sign only after the gate resolves for the caller", async () => {
  for (const [label, message, method] of signingRequests) {
    const ctx = routerFixture();
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(message, page));
    await flush();
    assert.equal(ctx.opened.length, 1, label);
    assert.equal(box.response === null, true, label);
    assert.deepEqual(ctx.named(method), [], label);

    const wrong = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], WRONG), repromptWindow);
    assert.equal(wrong.ok, false, label);
    if (!wrong.ok) {
      assert.equal(wrong.error.code, "authFailed", label);
    }
    await flush();
    assert.equal(box.response === null, true, label);
    assert.deepEqual(ctx.named(method), [], label);

    const right = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], RIGHT), repromptWindow);
    assert.deepEqual(right, { ok: true, result: { verified: true } }, label);
    await flush();
    assert.equal(box.response?.ok, true, label);
    assert.equal(ctx.named(method).length, 1, label);
    assert.deepEqual(ctx.signed, [`${label}:guarded`], label);
    assert.deepEqual(ctx.closed, [101], label);
    assert.equal(JSON.stringify(box.response).includes(ctx.opened[0]!), false, label);
  }
});

test("a verification for one caller's ceremony never signs for another tab or frame", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  const first = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), contentFrame(5, 0)));
  await flush();
  const second = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), contentFrame(6, 0)));
  await flush();
  const third = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), contentFrame(5, 3)));
  await flush();
  assert.equal(ctx.opened.length, 3);
  await ctx.router.handleRuntimeMessage(submission(ctx.opened[1], RIGHT), repromptWindow);
  await flush();
  assert.equal(first.response === null, true);
  assert.equal(second.response?.ok, true);
  assert.equal(third.response === null, true);
  assert.deepEqual(ctx.signed, ["assert:guarded"]);
  ctx.router.repromptGate?.tabRemoved(5);
  await flush();
  assert.equal(first.response?.ok, false);
  assert.equal(third.response?.ok, false);
  assert.deepEqual(ctx.signed, ["assert:guarded"]);
});

test("on gate rejection the standalone vault neither signs nor creates", async () => {
  const cancels: Array<[string, (ctx: ReturnType<typeof routerFixture>) => Promise<void>]> = [
    ["window closed", async (ctx) => ctx.router.repromptGate?.windowClosed(101)],
    ["tab removed", async (ctx) => ctx.router.repromptGate?.tabRemoved(5)],
    [
      "explicit lock",
      async (ctx) => {
        const res = await ctx.router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
        assert.equal(res.ok, true);
      },
    ],
    ["idle lock", async (ctx) => ctx.router.handleAlarm(IDLE_LOCK_ALARM)],
    [
      "superseded",
      async (ctx) => {
        void ctx.router.handleRuntimeMessage(assertion("guarded"), page);
        await flush();
      },
    ],
  ];
  for (const [label, message, method] of signingRequests) {
    for (const [cancelLabel, cancel] of cancels) {
      const where = `${label}: ${cancelLabel}`;
      const ctx = routerFixture();
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, page));
      await flush();
      await cancel(ctx);
      await flush();
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      assert.ok(ctx.closed.includes(101), where);
      const late = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], RIGHT), repromptWindow);
      assert.equal(late.ok, false, where);
      await flush();
      assert.deepEqual(ctx.named(method), [], where);
      assert.deepEqual(ctx.named("verifyMasterPassword"), [], where);
    }
  }
});

test("a plain item never opens the gate", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  for (const message of [assertion("plain"), creation("plain")]) {
    const res = await ctx.router.handleRuntimeMessage(message, page);
    assert.equal(res.ok, true, JSON.stringify(message));
  }
  assert.deepEqual(ctx.signed, ["assert:plain", "create:plain"]);
  assert.deepEqual(ctx.opened, []);
});

test("privileged callers and a router without an opener still refuse reprompt items without opening the gate", async () => {
  const withGate = routerFixture();
  await withGate.ready();
  for (const [label, message] of signingRequests) {
    const res = await withGate.router.handleRuntimeMessage(message, popupSender);
    assert.equal(res.ok, false, label);
    if (!res.ok) {
      assert.equal(res.error.code, "repromptRequired", label);
    }
  }
  assert.deepEqual(withGate.opened, []);
  assert.deepEqual(withGate.signed, []);

  const withoutGate = routerFixture({ withOpener: false });
  await withoutGate.ready();
  assert.equal(withoutGate.router.repromptGate, null);
  for (const [label, message] of signingRequests) {
    const res = await withoutGate.router.handleRuntimeMessage(message, page);
    assert.equal(res.ok, false, label);
    if (!res.ok) {
      assert.equal(res.error.code, "repromptRequired", label);
    }
  }
  assert.deepEqual(withoutGate.signed, []);
});

test("vault:submitRepromptVerification is refused with forbidden from content frames, the popup and other extension pages", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  const ceremonyId = ctx.opened[0];
  const refused = [
    ["content frame", page],
    ["other content frame", contentFrame(9, 0)],
    ["popup", popupSender],
    ["popup in a tab", { ...popupSender, origin: `chrome-extension://${EXT_ID}`, frameId: 0, tab: { id: 8 } }],
    ["options page", { id: EXT_ID, url: `${EXT_BASE}options.html` }],
    ["lookalike path", { id: EXT_ID, url: `${EXT_BASE}reprompt.html.evil` }],
    ["nested path", { id: EXT_ID, url: `${EXT_BASE}x/reprompt.html` }],
    ["other extension", { id: "otherextension", url: "chrome-extension://otherextension/reprompt.html" }],
    ["web page named reprompt", { ...page, url: "https://github.com/reprompt.html" }],
  ] as const;
  for (const [label, sender] of refused) {
    const res = await ctx.router.handleRuntimeMessage(submission(ceremonyId, RIGHT), sender);
    assert.equal(res.ok, false, label);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden", label);
    }
  }
  assert.deepEqual(ctx.named("verifyMasterPassword"), []);
  assert.equal(box.response === null, true);
  assert.deepEqual(ctx.signed, []);
});

test("vault:submitRepromptVerification from reprompt.html reaches the gate, in a tab or not", async () => {
  for (const [label, sender] of [
    ["window", repromptWindow],
    ["tab", repromptTab],
    ["bare url", { id: EXT_ID, url: `${EXT_BASE}reprompt.html` }],
  ] as const) {
    const ctx = routerFixture();
    await ctx.ready();
    assert.deepEqual(classifySender(sender, { id: EXT_ID, baseUrl: EXT_BASE }), { kind: "repromptPage" }, label);
    const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
    await flush();
    const res = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], RIGHT), sender);
    assert.deepEqual(res, { ok: true, result: { verified: true } }, label);
    await flush();
    assert.equal(box.response?.ok, true, label);
    assert.deepEqual(ctx.named("verifyMasterPassword").map((call) => call.args), [[RIGHT]], label);
  }
});

test("reprompt.html can send nothing but the verification submit", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  for (const message of [
    { type: "vault:getStatus" },
    { type: "vault:getItem", id: "guarded" },
    { type: "vault:verifyMasterPassword", masterPassword: RIGHT },
    assertion("guarded"),
    { type: "vault:lock" },
  ] as RuntimeRequest[]) {
    for (const sender of [repromptWindow, repromptTab]) {
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, false, message.type);
      if (!res.ok) {
        assert.equal(res.error.code, "forbidden", message.type);
      }
    }
  }
  assert.deepEqual(ctx.calls, []);
});

test("a malformed or unknown submit is refused before any verify", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  for (const message of [
    submission(undefined, RIGHT),
    submission(42, RIGHT),
    submission("unknown", RIGHT),
    submission("unknown", undefined),
  ]) {
    const res = await ctx.router.handleRuntimeMessage(message, repromptWindow);
    assert.equal(res.ok, false, JSON.stringify(message));
  }
  const noGate = routerFixture({ withOpener: false });
  await noGate.ready();
  const res = await noGate.router.handleRuntimeMessage(submission("unknown", RIGHT), repromptWindow);
  assert.equal(res.ok, false);
  assert.deepEqual(ctx.named("verifyMasterPassword"), []);
  assert.deepEqual(noGate.named("verifyMasterPassword"), []);
});

test("a submitted wrong password appears nowhere but in the verify function's argument", async () => {
  for (const [label, verify] of [
    [
      "vault error",
      async (masterPassword: string) => {
        throw new VaultError("authFailed", `wrong password ${masterPassword}`);
      },
    ],
    [
      "plain error",
      async (masterPassword: string) => {
        throw new Error(`wrong password ${masterPassword}`);
      },
    ],
  ] as const) {
    const ctx = routerFixture({ verify });
    await ctx.ready();
    const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
    await flush();
    const res = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], WRONG), repromptWindow);
    assert.equal(res.ok, false, label);
    assert.equal(JSON.stringify(res).includes(WRONG), false, label);
    ctx.router.repromptGate?.locked();
    await flush();
    assert.equal(box.response?.ok, false, label);
    assert.equal(JSON.stringify(box.response).includes(WRONG), false, label);
    const recorded = ctx.calls.filter((call) => call.name !== "verifyMasterPassword");
    assert.equal(JSON.stringify(recorded).includes(WRONG), false, label);
    assert.deepEqual(ctx.named("verifyMasterPassword").map((call) => call.args), [[WRONG]], label);
    assert.equal(ctx.opened.some((id) => id.includes(WRONG)), false, label);
  }
});
