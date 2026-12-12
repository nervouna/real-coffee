import assert from "node:assert/strict";
import test from "node:test";
import type { NativeClient } from "../src/bridge/nativeClient.ts";
import { IDLE_LOCK_ALARM, VaultRouter } from "../src/background/vaultRouter.ts";
import { classifySender } from "../src/background/senderPolicy.ts";
import { type RepromptLifecycleEvents, wireRepromptLifecycle } from "../src/background/repromptLifecycle.ts";
import type { RepromptWindowOpener } from "../src/background/repromptVerification.ts";
import { createRepromptWindowOpener, type RepromptWindowCreateData } from "../src/background/repromptWindow.ts";
import type { RuntimeRequest, RuntimeResponse } from "../src/shared/messages.ts";
import { type PasskeySummary, VaultError, type VaultItem, type VaultItemSummary } from "../src/shared/types.ts";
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
const documentOf = (tabId: number, frameId: number) => `doc-${tabId}-${frameId}`;
const contentFrame = (tabId: number, frameId: number) => ({
  id: EXT_ID,
  url: "https://github.com/login",
  origin: "https://github.com",
  frameId,
  tab: { id: tabId },
  documentId: documentOf(tabId, frameId),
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

const credentialOf = (itemId: string) => `cred-${itemId}`;

function passkeyOf(item: VaultItem): PasskeySummary {
  return {
    itemId: item.id,
    itemName: item.name,
    username: item.login?.username ?? null,
    credentialId: credentialOf(item.id),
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

function summaryOf(item: VaultItem): VaultItemSummary {
  return {
    id: item.id,
    name: item.name,
    cipherType: item.cipherType,
    folderId: null,
    favorite: false,
    reprompt: item.reprompt,
    username: item.login?.username ?? null,
    subtitle: item.login?.username ?? null,
    uris: item.login?.uris ?? [],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["domainContext"],
  };
}

function routerFixture(
  options: {
    withOpener?: boolean;
    opener?: RepromptWindowOpener;
    verify?: (masterPassword: string) => Promise<void>;
    duringGetItem?: () => void;
  } = {},
) {
  const items = [loginItem("plain", null), loginItem("guarded", 1)];
  const calls: Array<{ name: string; args: unknown[] }> = [];
  const signed: string[] = [];
  const opened: string[] = [];
  const closed: number[] = [];
  const lookups: Array<[number, number]> = [];
  let lookup = async (tabId: number, frameId: number): Promise<string | null> => documentOf(tabId, frameId);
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
      options.duringGetItem?.();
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
    async listPasskeysForRp(
      params: { rpId: string; allowCredentialIds?: string[] },
      listOptions?: { includeReprompt?: boolean },
    ) {
      calls.push({ name: "listPasskeysForRp", args: [params, listOptions] });
      return items
        .filter((item) => listOptions?.includeReprompt === true || item.reprompt !== 1)
        .filter((item) => params.allowCredentialIds?.includes(credentialOf(item.id)) ?? true)
        .map((item) => passkeyOf(item));
    },
    async listItemsForUri(uri: string) {
      calls.push({ name: "listItemsForUri", args: [uri] });
      return items.map((item) => summaryOf(item));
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
  const alarms = new MockAlarms();
  const router = new VaultRouter({
    nativeClient: native as unknown as NativeClient,
    standaloneVault: standalone as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    settingsStore,
    alarms,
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
        : (options.opener ?? {
            async open(ceremonyId: string) {
              opened.push(ceremonyId);
              nextWindow += 1;
              return nextWindow;
            },
            async close(windowId: number) {
              closed.push(windowId);
            },
          }),
  });
  const named = (name: string) => calls.filter((call) => call.name === name);
  return {
    router,
    alarms,
    calls,
    named,
    signed,
    opened,
    closed,
    lookups,
    setLookup(next: (tabId: number, frameId: number) => Promise<string | null>) {
      lookup = next;
    },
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

const description = (ceremonyId: unknown) =>
  ({ type: "vault:describeRepromptCeremony", ceremonyId }) as RuntimeRequest;

const loginSubframe = {
  ...contentFrame(5, 3),
  url: "https://accounts.github.com/sso",
  origin: "https://accounts.github.com",
};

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
    assert.deepEqual(ctx.lookups, [[5, 0], [5, 0]], label);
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

test("reprompt.html can send nothing but the verification submit and the ceremony describe", async () => {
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
      assert.deepEqual(
        res,
        { ok: false, error: { code: "forbidden", message: "Message is not available to the reprompt page" } },
        message.type,
      );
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

const replacedDocuments: Array<[string, (tabId: number, frameId: number) => Promise<string | null>]> = [
  ["another document", async () => "doc-replaced"],
  ["frame gone", async () => null],
  ["lookup rejects", async () => Promise.reject(new Error("No frame with id"))],
];

test("a reprompt passkey is neither created nor asserted when the caller's document changed while the master password was checked", async () => {
  for (const [label, message, method] of signingRequests) {
    for (const [lookupLabel, lookup] of replacedDocuments) {
      const where = `${label}: ${lookupLabel}`;
      const ctx = routerFixture();
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, page));
      await flush();
      assert.equal(ctx.opened.length, 1, where);
      ctx.setLookup(lookup);
      const right = await ctx.router.handleRuntimeMessage(submission(ctx.opened[0], RIGHT), repromptWindow);
      assert.deepEqual(right, { ok: true, result: { verified: true } }, where);
      await flush();
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      assert.deepEqual(ctx.named(method), [], where);
      assert.deepEqual(ctx.signed, [], where);
    }
  }
});

test("no master-password window opens for a caller without a documentId or whose document is already gone at the gate", async () => {
  const { documentId: _documentId, ...withoutDocument } = page;
  const callers: Array<[string, object, ((ctx: ReturnType<typeof routerFixture>) => void) | null]> = [
    ["no documentId", withoutDocument, null],
    ["empty documentId", { ...page, documentId: "" }, null],
    ["numeric documentId", { ...page, documentId: 42 }, null],
  ];
  for (const [lookupLabel, lookup] of replacedDocuments) {
    callers.push([`${lookupLabel} before the gate`, page, (ctx) => ctx.setLookup(lookup)]);
  }
  for (const [label, message, method] of signingRequests) {
    for (const [callerLabel, sender, arrange] of callers) {
      const where = `${label}: ${callerLabel}`;
      let ctx: ReturnType<typeof routerFixture> | null = null;
      ctx = routerFixture({ duringGetItem: () => arrange?.(ctx!) });
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, sender));
      await flush();
      assert.deepEqual(ctx.opened, [], where);
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      assert.deepEqual(ctx.named(method), [], where);
      assert.deepEqual(ctx.named("getItem").map((call) => call.args), [["guarded"]], where);
    }
  }
});

test("a plain item signs for a caller without a documentId and never looks the document up", async () => {
  const { documentId: _documentId, ...withoutDocument } = page;
  const ctx = routerFixture();
  await ctx.ready();
  ctx.setLookup(async () => null);
  for (const message of [assertion("plain"), creation("plain")]) {
    for (const sender of [withoutDocument, page]) {
      const res = await ctx.router.handleRuntimeMessage(message, sender);
      assert.equal(res.ok, true, JSON.stringify(message));
    }
  }
  assert.deepEqual(ctx.signed, ["assert:plain", "assert:plain", "create:plain", "create:plain"]);
  assert.deepEqual(ctx.opened, []);
  assert.deepEqual(ctx.lookups, []);
});

test("classifySender passes a non-empty string documentId to the content caller and leaves any other out", () => {
  const identity = { id: EXT_ID, baseUrl: EXT_BASE };
  const expected = {
    kind: "content",
    tabId: 5,
    frameId: 0,
    url: "https://github.com/login",
    origin: "https://github.com",
  };
  assert.deepEqual(classifySender(page, identity), { ...expected, documentId: "doc-5-0" });
  const { documentId: _documentId, ...withoutDocument } = page;
  for (const [label, sender] of [
    ["missing", withoutDocument],
    ["number", { ...page, documentId: 42 }],
    ["empty", { ...page, documentId: "" }],
    ["object", { ...page, documentId: { id: "doc-5-0" } }],
    ["null", { ...page, documentId: null }],
  ] as const) {
    const caller = classifySender(sender, identity);
    assert.deepEqual(caller, expected, label);
    assert.equal(caller !== null && "documentId" in caller, false, label);
  }
});

test("vault:describeRepromptCeremony from reprompt.html answers the caller's origin and the vault item's name", async () => {
  for (const [label, message] of signingRequests) {
    for (const [callerLabel, sender, origin] of [
      ["top frame", page, "https://github.com"],
      ["subframe", loginSubframe, "https://accounts.github.com"],
    ] as const) {
      const where = `${label}: ${callerLabel}`;
      const ctx = routerFixture();
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, sender));
      await flush();
      assert.equal(ctx.opened.length, 1, where);
      for (const reprompt of [repromptWindow, repromptTab]) {
        const res = await ctx.router.handleRuntimeMessage(description(ctx.opened[0]), reprompt);
        assert.deepEqual(res, { ok: true, result: { origin, itemName: "Item guarded" } }, where);
      }
      assert.deepEqual(ctx.named("getItem").map((call) => call.args), [["guarded"]], where);
      assert.equal(box.response === null, true, where);
      assert.deepEqual(ctx.signed, [], where);
      assert.deepEqual(ctx.named("verifyMasterPassword"), [], where);
    }
  }
});

test("each pending ceremony is described from its own caller, and not once it resolves or is cancelled", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  const top = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  const sub = pending(ctx.router.handleRuntimeMessage(creation("guarded"), loginSubframe));
  await flush();
  const [topId, subId] = ctx.opened;
  assert.deepEqual(await ctx.router.handleRuntimeMessage(description(subId), repromptWindow), {
    ok: true,
    result: { origin: "https://accounts.github.com", itemName: "Item guarded" },
  });
  assert.deepEqual(await ctx.router.handleRuntimeMessage(description(topId), repromptWindow), {
    ok: true,
    result: { origin: "https://github.com", itemName: "Item guarded" },
  });
  await ctx.router.handleRuntimeMessage(submission(topId, RIGHT), repromptWindow);
  ctx.router.repromptGate?.frameNavigated(5, 3);
  await flush();
  assert.equal(top.response?.ok, true);
  assert.equal(sub.response?.ok, false);
  for (const ceremonyId of [topId, subId, "unknown", undefined, 42]) {
    const res = await ctx.router.handleRuntimeMessage(description(ceremonyId), repromptWindow);
    assert.equal(res.ok, false, String(ceremonyId));
    if (!res.ok) {
      assert.notEqual(res.error.code, "internalError", String(ceremonyId));
    }
  }
  const noGate = routerFixture({ withOpener: false });
  await noGate.ready();
  const res = await noGate.router.handleRuntimeMessage(description("unknown"), repromptWindow);
  assert.equal(res.ok, false);
  if (!res.ok) {
    assert.equal(res.error.code, "forbidden");
  }
});

test("vault:describeRepromptCeremony is refused with forbidden from content frames and privileged pages", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  const ceremonyId = ctx.opened[0];
  const refused = [
    ["calling content frame", page],
    ["other content frame", contentFrame(9, 0)],
    ["subframe", loginSubframe],
    ["popup", popupSender],
    ["popup in a tab", { ...popupSender, origin: `chrome-extension://${EXT_ID}`, frameId: 0, tab: { id: 8 } }],
    ["options page", { id: EXT_ID, url: `${EXT_BASE}options.html` }],
    ["lookalike path", { id: EXT_ID, url: `${EXT_BASE}reprompt.html.evil` }],
  ] as const;
  for (const [label, sender] of refused) {
    const res = await ctx.router.handleRuntimeMessage(description(ceremonyId), sender);
    assert.equal(res.ok, false, label);
    if (!res.ok) {
      assert.equal(res.error.code, "forbidden", label);
    }
    assert.equal(JSON.stringify(res).includes("Item guarded"), false, label);
  }
  assert.deepEqual(await ctx.router.handleRuntimeMessage(description(ceremonyId), repromptWindow), {
    ok: true,
    result: { origin: "https://github.com", itemName: "Item guarded" },
  });
  assert.equal(box.response === null, true);
});

test("a describe from reprompt.html never schedules or reschedules the idle-lock alarm", async () => {
  const ctx = routerFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  const created = ctx.alarms.created.length;
  const cleared = ctx.alarms.cleared.length;
  for (const sender of [repromptWindow, repromptTab]) {
    const res = await ctx.router.handleRuntimeMessage(description(ctx.opened[0]), sender);
    assert.equal(res.ok, true);
  }
  assert.equal(ctx.alarms.created.length, created);
  assert.equal(ctx.alarms.cleared.length, cleared);
  assert.equal(box.response === null, true);
  await ctx.router.handleRuntimeMessage({ type: "vault:touchActivity" }, popupSender);
  assert.equal(ctx.alarms.created.length, created + 1);
});

function chromeEvent<Args extends unknown[]>() {
  const listeners: Array<(...args: Args) => void> = [];
  return {
    listeners,
    addListener(listener: (...args: Args) => void) {
      listeners.push(listener);
    },
    fire(...args: Args) {
      for (const listener of listeners) {
        listener(...args);
      }
    },
  };
}

function popupWindowFixture() {
  const onCommitted = chromeEvent<[{ tabId: number; frameId: number; url: string }]>();
  const onTabRemoved = chromeEvent<[number, { windowId: number; isWindowClosing: boolean }]>();
  const onWindowRemoved = chromeEvent<[number]>();
  const created: RepromptWindowCreateData[] = [];
  const removed: number[] = [];
  let nextWindow = 300;
  const windows = {
    async create(createData: RepromptWindowCreateData) {
      created.push(createData);
      nextWindow += 1;
      return { id: nextWindow };
    },
    async remove(windowId: number) {
      removed.push(windowId);
      setImmediate(() => onWindowRemoved.fire(windowId));
    },
  };
  const ctx = routerFixture({
    opener: createRepromptWindowOpener({ windows, getURL: (path) => `${EXT_BASE}${path}` }),
  });
  const events: RepromptLifecycleEvents = {
    webNavigation: { onCommitted },
    tabs: { onRemoved: onTabRemoved },
    windows: { onRemoved: onWindowRemoved },
  };
  assert.ok(ctx.router.repromptGate);
  wireRepromptLifecycle(ctx.router.repromptGate, events);
  const ceremonyOf = (index: number) => {
    const createData = created[index];
    assert.ok(createData);
    return new URL(createData.url).searchParams.get("ceremony");
  };
  const popupPage = (index: number) => {
    const url = created[index]!.url;
    return { id: EXT_ID, url, origin: `chrome-extension://${EXT_ID}`, frameId: 0, tab: { id: 900 + index } };
  };
  return { ...ctx, created, removed, onCommitted, onTabRemoved, onWindowRemoved, ceremonyOf, popupPage };
}

test("a standalone reprompt assert opens one popup window that carries only the ceremony id and ends when the window closes", async () => {
  const ctx = popupWindowFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  assert.equal(ctx.created.length, 1);
  const createData = ctx.created[0]!;
  assert.deepEqual({ ...createData, url: undefined }, {
    url: undefined,
    type: "popup",
    focused: true,
    width: 420,
    height: 360,
  });
  const url = new URL(createData.url);
  assert.equal(`${url.protocol}//${url.host}${url.pathname}`, `${EXT_BASE}reprompt.html`);
  assert.deepEqual([...url.searchParams.keys()], ["ceremony"]);
  assert.equal(url.hash, "");
  for (const secret of ["Item guarded", "Item+guarded", "Item%20guarded", "guarded", "github", "alice", "pw-"]) {
    assert.equal(createData.url.includes(secret), false, secret);
  }
  const ceremonyId = ctx.ceremonyOf(0);
  const described = await ctx.router.handleRuntimeMessage(description(ceremonyId), ctx.popupPage(0));
  assert.deepEqual(described, { ok: true, result: { origin: "https://github.com", itemName: "Item guarded" } });
  assert.equal(box.response === null, true);

  ctx.onWindowRemoved.fire(301);
  await flush();
  assert.equal(box.response?.ok, false);
  if (box.response && !box.response.ok) {
    assert.equal(box.response.error.code, "repromptRequired");
  }
  assert.deepEqual(ctx.named("assertPasskey"), []);
  assert.deepEqual(ctx.signed, []);
  assert.equal(ctx.created.length, 1);
});

test("the right master password from the popup window lets the assert continue and removes that window", async () => {
  const ctx = popupWindowFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), page));
  await flush();
  assert.equal(ctx.created.length, 1);
  const res = await ctx.router.handleRuntimeMessage(submission(ctx.ceremonyOf(0), RIGHT), ctx.popupPage(0));
  assert.deepEqual(res, { ok: true, result: { verified: true } });
  await flush();
  await flush();
  assert.equal(box.response?.ok, true);
  assert.deepEqual(ctx.signed, ["assert:guarded"]);
  assert.deepEqual(ctx.removed, [301]);
  assert.equal(ctx.created.length, 1);
});

test("closing the window, navigating the calling frame or its top frame, closing the calling tab and locking each end the ceremony through Chrome events", async () => {
  const cancels: Array<[string, object, (ctx: ReturnType<typeof popupWindowFixture>) => Promise<void>]> = [
    ["window removed", page, async (ctx) => ctx.onWindowRemoved.fire(301)],
    ["top frame navigated", page, async (ctx) => ctx.onCommitted.fire({ tabId: 5, frameId: 0, url: "https://evil.test/" })],
    [
      "calling subframe navigated",
      loginSubframe,
      async (ctx) => ctx.onCommitted.fire({ tabId: 5, frameId: 3, url: "https://evil.test/" }),
    ],
    [
      "top frame of a calling subframe navigated",
      loginSubframe,
      async (ctx) => ctx.onCommitted.fire({ tabId: 5, frameId: 0, url: "https://evil.test/" }),
    ],
    ["calling tab removed", page, async (ctx) => ctx.onTabRemoved.fire(5, { windowId: 1, isWindowClosing: false })],
    [
      "lock",
      page,
      async (ctx) => {
        const res = await ctx.router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
        assert.equal(res.ok, true);
      },
    ],
  ];
  for (const [label, message, method] of signingRequests) {
    for (const [cancelLabel, caller, cancel] of cancels) {
      const where = `${label}: ${cancelLabel}`;
      const ctx = popupWindowFixture();
      await ctx.ready();
      const box = pending(ctx.router.handleRuntimeMessage(message, caller));
      await flush();
      assert.equal(ctx.created.length, 1, where);
      await cancel(ctx);
      await flush();
      assert.equal(box.response?.ok, false, where);
      if (box.response && !box.response.ok) {
        assert.equal(box.response.error.code, "repromptRequired", where);
      }
      assert.ok(ctx.removed.includes(301), where);
      const late = await ctx.router.handleRuntimeMessage(submission(ctx.ceremonyOf(0), RIGHT), ctx.popupPage(0));
      assert.equal(late.ok, false, where);
      await flush();
      assert.deepEqual(ctx.named(method), [], where);
      assert.deepEqual(ctx.named("verifyMasterPassword"), [], where);
    }
  }
});

test("navigations and closes of unrelated tabs, frames and windows leave the popup ceremony pending", async () => {
  const ctx = popupWindowFixture();
  await ctx.ready();
  const box = pending(ctx.router.handleRuntimeMessage(assertion("guarded"), loginSubframe));
  await flush();
  ctx.onCommitted.fire({ tabId: 5, frameId: 4, url: "https://ads.test/" });
  ctx.onCommitted.fire({ tabId: 6, frameId: 0, url: "https://other.test/" });
  ctx.onTabRemoved.fire(6, { windowId: 1, isWindowClosing: false });
  ctx.onWindowRemoved.fire(1);
  await flush();
  assert.equal(box.response === null, true);
  assert.deepEqual(ctx.removed, []);
  const res = await ctx.router.handleRuntimeMessage(submission(ctx.ceremonyOf(0), RIGHT), ctx.popupPage(0));
  assert.deepEqual(res, { ok: true, result: { verified: true } });
  await flush();
  assert.equal(box.response?.ok, true);
});

const passkeyListing = { type: "vault:listPasskeysForRp", rpId: "github.com" } as RuntimeRequest;
const targetListing = { type: "vault:listPasskeyTargets", uri: "https://github.com" } as RuntimeRequest;
const credentialAssertion = {
  type: "vault:assertPasskey",
  request: { rpId: "github.com", challenge: "Y2hhbGxlbmdl", credentialId: credentialOf("guarded") },
} as RuntimeRequest;

function listed(res: RuntimeResponse, key: "passkeys" | "items", field: "itemId" | "id"): string[] {
  assert.equal(res.ok, true, JSON.stringify(res));
  const entries = (res as unknown as { result: Record<string, Array<Record<string, unknown>>> }).result[key]!;
  return entries.map((entry) => entry[field] as string);
}

test("with the popup-window opener a page lists the reprompt item's passkey and login, and asserting by credential alone opens one window", async () => {
  const ctx = popupWindowFixture();
  await ctx.ready();
  assert.deepEqual(listed(await ctx.router.handleRuntimeMessage(passkeyListing, page), "passkeys", "itemId"), [
    "plain",
    "guarded",
  ]);
  assert.deepEqual(listed(await ctx.router.handleRuntimeMessage(targetListing, page), "items", "id"), [
    "plain",
    "guarded",
  ]);
  assert.deepEqual(ctx.created, []);
  assert.deepEqual(ctx.named("verifyMasterPassword"), []);

  const box = pending(ctx.router.handleRuntimeMessage(credentialAssertion, page));
  await flush();
  await flush();
  assert.equal(ctx.created.length, 1);
  assert.equal(box.response === null, true);
  assert.deepEqual(ctx.signed, []);
  const res = await ctx.router.handleRuntimeMessage(submission(ctx.ceremonyOf(0), RIGHT), ctx.popupPage(0));
  assert.deepEqual(res, { ok: true, result: { verified: true } });
  await flush();
  await flush();
  assert.equal(box.response?.ok, true);
  assert.deepEqual(ctx.signed, ["assert:guarded"]);
  assert.equal(ctx.created.length, 1);
  assert.deepEqual(ctx.removed, [301]);
});

test("without an opener neither list carries a reprompt item and asserting by its credential alone fails without opening anything", async () => {
  const ctx = routerFixture({ withOpener: false });
  await ctx.ready();
  assert.equal(ctx.router.repromptGate, null);
  assert.deepEqual(listed(await ctx.router.handleRuntimeMessage(passkeyListing, page), "passkeys", "itemId"), [
    "plain",
  ]);
  assert.deepEqual(listed(await ctx.router.handleRuntimeMessage(targetListing, page), "items", "id"), ["plain"]);
  const res = await ctx.router.handleRuntimeMessage(credentialAssertion, page);
  assert.equal(res.ok, false);
  if (!res.ok) {
    assert.ok(["notFound", "repromptRequired"].includes(res.error.code), res.error.code);
  }
  assert.deepEqual(ctx.opened, []);
  assert.deepEqual(ctx.signed, []);
  assert.deepEqual(ctx.named("verifyMasterPassword"), []);
});
