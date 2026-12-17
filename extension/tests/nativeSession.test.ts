import assert from "node:assert/strict";
import test from "node:test";
import { NativeClient, type NativeVaultStatusRaw } from "../src/bridge/nativeClient.ts";
import { ClipboardService } from "../src/background/clipboard.ts";
import { IDLE_LOCK_ALARM, VaultRouter } from "../src/background/vaultRouter.ts";
import { VaultError, type VaultItem, type VaultStatus } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { FakeNativeHostFactory, flushMicrotasks, type NativeFrame } from "./fakeNativeHost.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";

const EXT_ID = "extensionidextensionidextension";
const EXT_BASE = `chrome-extension://${EXT_ID}/`;
const popupSender = { id: EXT_ID, url: `${EXT_BASE}popup.html` };
const PAGE_URL = "https://github.com/login";
const SECRET = "native-session-canary-pw";

function pageSender(url = PAGE_URL, frameId = 0, tabId = 7) {
  return { id: EXT_ID, url, origin: new URL(url).origin, frameId, tab: { id: tabId } };
}

function loginItem(): VaultItem {
  return {
    id: "gh",
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: "GitHub",
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: {
      username: "octocat",
      password: SECRET,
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

function standaloneVault(standaloneStatus: "signedOut" | "locked" = "signedOut"): StandaloneVault {
  const status: VaultStatus = {
    status: standaloneStatus,
    transport: "wasm",
    nativeAvailable: false,
    email: null,
    baseUrl: standaloneStatus === "signedOut" ? null : "https://standalone.example",
    canUnlockWithBiometrics: false,
    lastSyncAt: null,
    version: null,
  };
  return {
    getStatus: async (nativeAvailable = false) => ({ ...status, nativeAvailable }),
    lock: async () => {
      throw new VaultError("notSignedIn", "Not signed in");
    },
  } as unknown as StandaloneVault;
}

async function makeRouter(
  transport: "native" | "auto" | "wasm" = "native",
  factory = new FakeNativeHostFactory({ items: [loginItem()] }),
  standaloneStatus: "signedOut" | "locked" = "signedOut",
) {
  const localStorage = new MemoryStorageArea();
  const settingsStore = new SettingsStore(localStorage);
  await settingsStore.save({ transportPreference: transport, lockTimeoutMinutes: 10 });
  const alarms = new MockAlarms();
  const nativeClient = new NativeClient({ connectNative: factory.connect });
  const router = new VaultRouter({
    nativeClient,
    standaloneVault: standaloneVault(standaloneStatus),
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
    getFrames: async () => [{ frameId: 0, parentFrameId: -1, url: PAGE_URL }],
    getActiveTabId: async () => 7,
  });
  return { router, factory, nativeClient };
}

async function stashCapture(router: VaultRouter): Promise<void> {
  const stashed = await router.handleRuntimeMessage(
    {
      type: "vault:stashCapture",
      capture: { title: "GitHub", username: "octocat", password: SECRET },
    },
    pageSender(),
  );
  assert.equal(stashed.ok, true);
}

async function takeCapturedUsername(router: VaultRouter): Promise<string | null> {
  const capture = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, pageSender());
  assert.equal(capture.ok, true);
  return capture.ok ? (capture.result.capture?.username ?? null) : null;
}

function framesSince(factory: FakeNativeHostFactory, start: number): NativeFrame[] {
  return factory.frames.slice(start);
}

function track<T>(promise: Promise<T>): { settled: () => boolean; promise: Promise<T> } {
  let done = false;
  const observed = promise.finally(() => {
    done = true;
  });
  observed.catch(() => {});
  return { settled: () => done, promise: observed };
}

test("an unlock on one port serves later getItem calls on that port and a second port starts locked", async () => {
  const { router, factory } = await makeRouter();

  const unlocked = await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  assert.equal(unlocked.ok, true);
  if (unlocked.ok) {
    assert.equal(unlocked.result.status, "unlocked");
  }

  const first = await router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender);
  assert.equal(first.ok, true);
  const second = await router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender);
  assert.equal(second.ok, true);
  assert.equal(factory.hosts.length, 1);

  factory.current.port.exit();
  const afterRestart = await router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender);
  assert.equal(afterRestart.ok, false);
  if (!afterRestart.ok) {
    assert.equal(afterRestart.error.code, "locked");
  }
  assert.equal(factory.hosts.length, 2);

  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.status, "locked");
  }
});

test("concurrent requests during a connect share one port and request ids are unique", async () => {
  const factory = new FakeNativeHostFactory();
  const client = new NativeClient({ connectNative: factory.connect });

  const results = await Promise.all([client.ping(), client.getStatus(), client.ping(), client.getStatus()]);
  assert.equal(results.length, 4);
  assert.equal(factory.hosts.length, 1);
  assert.deepEqual(factory.applications, ["io.damao.realcoffee"]);
  const ids = factory.frames.map((frame) => frame.id);
  assert.equal(new Set(ids).size, ids.length);
  assert.ok(ids.every((id) => typeof id === "string"));
});

test("a port drop rejects every pending request and the router falls back to locked", async () => {
  const { router, factory } = await makeRouter();
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  const stashed = await router.handleRuntimeMessage(
    {
      type: "vault:stashCapture",
      capture: { title: "GitHub", username: "octocat", password: SECRET },
    },
    pageSender(),
  );
  assert.equal(stashed.ok, true);

  factory.current.holdResponses = true;
  const search = router.handleRuntimeMessage({ type: "vault:searchItems", query: "git" }, popupSender);
  const getItem = router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender);
  await flushMicrotasks();
  assert.equal(factory.current.held.length, 2);

  factory.current.port.exit();
  const [searchResult, getItemResult] = await Promise.all([search, getItem]);
  for (const result of [searchResult, getItemResult]) {
    assert.equal(result.ok, false);
    if (!result.ok) {
      assert.equal(result.error.code, "nativeUnavailable");
    }
  }

  const capture = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, pageSender());
  assert.equal(capture.ok, true);
  if (capture.ok) {
    assert.equal(capture.result.capture, null);
  }
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.status, "locked");
  }
});

test("a pushed locked frame moves the router to locked and never resolves a pending request", async () => {
  const { router, factory } = await makeRouter();
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  await router.handleRuntimeMessage(
    {
      type: "vault:stashCapture",
      capture: { title: "GitHub", username: "octocat", password: SECRET },
    },
    pageSender(),
  );

  const host = factory.current;
  host.holdResponses = true;
  const pending = track(router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender));
  await flushMicrotasks();
  const held = host.held.at(-1);
  assert.ok(held);

  host.pushLocked();
  host.port.deliver({ ok: true, result: loginItem() });
  await flushMicrotasks();
  assert.equal(pending.settled(), false);

  const capture = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, pageSender());
  assert.equal(capture.ok, true);
  if (capture.ok) {
    assert.equal(capture.result.capture, null);
  }

  host.fail(held, "locked", "Vault is locked.");
  const result = await pending.promise;
  assert.equal(result.ok, false);
  if (!result.ok) {
    assert.equal(result.error.code, "locked");
  }

  host.holdResponses = false;
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.status, "locked");
  }
});

test("responses with unknown, already answered or timed-out ids resolve nothing", async () => {
  const factory = new FakeNativeHostFactory();
  const client = new NativeClient({
    connectNative: factory.connect,
    timeoutMs: 2000,
    pingTimeoutMs: 30,
  });
  const unlockedStatus = { status: "unlocked" };

  const first = track(client.getStatus());
  await flushMicrotasks();
  const host = factory.current;
  host.holdResponses = true;
  const answered = track(client.getStatus());
  const late = track(client.ping());
  await flushMicrotasks();
  const [answeredFrame, lateFrame] = host.held;
  assert.ok(answeredFrame && lateFrame);

  const firstStatus = (await first.promise) as NativeVaultStatusRaw;
  assert.equal(firstStatus.status, "locked");

  await assert.rejects(late.promise, (error: unknown) => {
    assert.ok(error instanceof VaultError);
    assert.equal(error.code, "nativeUnavailable");
    return true;
  });

  host.port.deliver({ id: "rc-999", ok: true, result: { ...host.statusResult(), ...unlockedStatus } });
  host.port.deliver({ id: lateFrame.id, ok: true, result: { ...host.statusResult(), ...unlockedStatus } });
  await flushMicrotasks();
  assert.equal(answered.settled(), false);

  host.respond(answeredFrame, host.statusResult());
  assert.equal(((await answered.promise) as NativeVaultStatusRaw).status, "locked");

  const next = track(client.getStatus());
  await flushMicrotasks();
  const nextFrame = host.held.at(-1);
  assert.ok(nextFrame);
  host.port.deliver({ id: answeredFrame.id, ok: true, result: { ...host.statusResult(), ...unlockedStatus } });
  host.port.deliver({ id: lateFrame.id, ok: true, result: { ...host.statusResult(), ...unlockedStatus } });
  await flushMicrotasks();
  assert.equal(next.settled(), false);

  host.respond(nextFrame, host.statusResult());
  assert.equal(((await next.promise) as NativeVaultStatusRaw).status, "locked");
});

test("only requests that count as activity carry userActivity to the host", async () => {
  const { router, factory } = await makeRouter();
  const sent = (start: number) => framesSince(factory, start);

  let mark = factory.frames.length;
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  assert.ok(sent(mark).length > 0);
  assert.ok(sent(mark).every((frame) => frame.userActivity === true));

  mark = factory.frames.length;
  const pageList = await router.handleRuntimeMessage(
    { type: "vault:listItemsForUri", uri: PAGE_URL },
    pageSender(),
  );
  assert.equal(pageList.ok, true);
  assert.ok(sent(mark).length > 0);
  assert.ok(sent(mark).every((frame) => !("userActivity" in frame)));

  mark = factory.frames.length;
  const pageFill = await router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, pageSender());
  assert.equal(pageFill.ok, true);
  assert.ok(sent(mark).every((frame) => !("userActivity" in frame)));

  mark = factory.frames.length;
  const userFill = await router.handleRuntimeMessage(
    { type: "vault:getItem", id: "gh", userInitiated: true },
    pageSender(),
  );
  assert.equal(userFill.ok, true);
  assert.ok(sent(mark).some((frame) => frame.method === "getItem"));
  assert.ok(sent(mark).every((frame) => frame.userActivity === true));

  mark = factory.frames.length;
  await router.handleRuntimeMessage({ type: "vault:getItem", id: "gh" }, popupSender);
  assert.ok(sent(mark).every((frame) => frame.userActivity === true));

  mark = factory.frames.length;
  await router.handleRuntimeMessage({ type: "vault:lock" }, popupSender);
  assert.deepEqual(
    sent(mark).map((frame) => frame.method),
    ["lock"],
  );
  assert.ok(sent(mark).every((frame) => !("userActivity" in frame)));
});

test("the idle alarm sends lock to a connected native host and never starts one", async () => {
  const { router, factory } = await makeRouter("native");
  await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  assert.equal(factory.current.status, "unlocked");

  const mark = factory.frames.length;
  await router.handleAlarm(IDLE_LOCK_ALARM);
  const sent = framesSince(factory, mark);
  assert.deepEqual(
    sent.map((frame) => frame.method),
    ["lock"],
  );
  assert.equal(sent[0]?.userActivity, undefined);
  assert.equal(factory.current.status, "locked");

  const idle = await makeRouter("auto");
  await idle.router.handleAlarm(IDLE_LOCK_ALARM);
  assert.equal(idle.factory.hosts.length, 0);

  const wasm = await makeRouter("wasm");
  await wasm.nativeClient.ping();
  const wasmMark = wasm.factory.frames.length;
  await wasm.router.handleAlarm(IDLE_LOCK_ALARM);
  assert.equal(wasm.factory.frames.length, wasmMark);
});

test("in standalone mode the availability probe closes its port once every probe is answered", async () => {
  const { router, factory, nativeClient } = await makeRouter("wasm");

  const statuses = await Promise.all([
    router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender),
    router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender),
  ]);
  for (const status of statuses) {
    assert.equal(status.ok, true);
    if (status.ok) {
      assert.equal(status.result.transport, "wasm");
      assert.equal(status.result.nativeAvailable, true);
    }
  }
  await flushMicrotasks();
  assert.equal(factory.hosts.length, 1);
  assert.equal(nativeClient.isConnected(), false);
  assert.ok(factory.hosts.every((host) => !host.port.connected));
});

test("a pending standalone capture survives the availability probe with or without a native host", async () => {
  for (const available of [false, true]) {
    const factory = new FakeNativeHostFactory({ items: [loginItem()] });
    factory.available = available;
    const { router, nativeClient } = await makeRouter("wasm", factory);
    const stashed = await router.handleRuntimeMessage(
      {
        type: "vault:stashCapture",
        capture: { title: "GitHub", username: "octocat", password: SECRET },
      },
      pageSender(),
    );
    assert.equal(stashed.ok, true);

    const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
    assert.equal(status.ok, true);
    if (status.ok) {
      assert.equal(status.result.nativeAvailable, available);
    }
    await flushMicrotasks();
    assert.equal(nativeClient.isConnected(), false);

    const capture = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, pageSender());
    assert.equal(capture.ok, true);
    if (capture.ok) {
      assert.equal(capture.result.capture?.username, "octocat");
      assert.equal(capture.result.capture?.password, SECRET);
    }
  }
});

test("in auto and native modes the native port stays open after a status read", async () => {
  for (const transport of ["auto", "native"] as const) {
    const { router, factory, nativeClient } = await makeRouter(transport);
    const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
    assert.equal(status.ok, true);
    if (status.ok) {
      assert.equal(status.result.transport, "native");
    }
    await flushMicrotasks();
    assert.equal(nativeClient.isConnected(), true);
    assert.equal(factory.hosts.length, 1);
    assert.equal(factory.current.port.connected, true);
  }
});

test("in auto mode without a native host a stashed capture survives the failed pings and their disconnects", async () => {
  const factory = new FakeNativeHostFactory({ items: [loginItem()] });
  factory.available = false;
  const { router, nativeClient } = await makeRouter("auto", factory);
  await stashCapture(router);

  for (let read = 0; read < 2; read += 1) {
    const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
    assert.equal(status.ok, true);
    if (status.ok) {
      assert.equal(status.result.transport, "wasm");
      assert.equal(status.result.nativeAvailable, false);
    }
    await flushMicrotasks();
  }
  assert.equal(factory.hosts.length, 3);
  assert.equal(nativeClient.isConnected(), false);
  assert.equal(await takeCapturedUsername(router), "octocat");
});

test("in auto mode with native signed out and standalone signed in a capture survives host pushes and disconnects", async () => {
  const factory = new FakeNativeHostFactory({ initialStatus: "signedOut", items: [loginItem()] });
  const { router } = await makeRouter("auto", factory, "locked");
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.transport, "wasm");
    assert.equal(status.result.nativeAvailable, true);
  }

  await stashCapture(router);
  factory.current.pushLocked();
  await flushMicrotasks();
  assert.equal(await takeCapturedUsername(router), "octocat");

  await stashCapture(router);
  factory.current.port.exit();
  await flushMicrotasks();
  assert.equal(await takeCapturedUsername(router), "octocat");
});

test("in auto mode with native active a locked push and a disconnect each clear pending captures", async () => {
  const { router, factory } = await makeRouter("auto");
  const unlocked = await router.handleRuntimeMessage({ type: "vault:unlockWithBiometrics" }, popupSender);
  assert.equal(unlocked.ok, true);
  if (unlocked.ok) {
    assert.equal(unlocked.result.transport, "native");
  }

  await stashCapture(router);
  factory.current.pushLocked();
  await flushMicrotasks();
  assert.equal(await takeCapturedUsername(router), null);

  await stashCapture(router);
  factory.current.port.exit();
  await flushMicrotasks();
  assert.equal(await takeCapturedUsername(router), null);
});

test("in native mode a status read alone makes host disconnects clear pending captures", async () => {
  const { router, factory } = await makeRouter("native");
  const status = await router.handleRuntimeMessage({ type: "vault:getStatus" }, popupSender);
  assert.equal(status.ok, true);
  if (status.ok) {
    assert.equal(status.result.transport, "native");
  }

  await stashCapture(router);
  factory.current.port.exit();
  await flushMicrotasks();
  assert.equal(await takeCapturedUsername(router), null);
});

test("native: a capture from the signed-in server's origin is refused and never kept", async () => {
  const { router } = await makeRouter("native");
  const capture = { title: "Vaultwarden", username: "", password: SECRET };
  const server = pageSender("https://native.example/#/lock");

  const policy = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, server);
  assert.equal(policy.ok && policy.result.allowed, false);
  const refused = await router.handleRuntimeMessage({ type: "vault:stashCapture", capture }, server);
  assert.equal(refused.ok, false);
  if (!refused.ok) {
    assert.equal(refused.error.code, "forbidden");
  }
  const taken = await router.handleRuntimeMessage({ type: "vault:takeCapture" }, server);
  assert.equal(taken.ok && taken.result.capture, null);

  const allowed = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, pageSender());
  assert.equal(allowed.ok && allowed.result.allowed, true);
  await stashCapture(router);
  assert.equal(await takeCapturedUsername(router), "octocat");
});

test("native: captures are refused while the native status cannot be read", async () => {
  const factory = new FakeNativeHostFactory({ items: [loginItem()] });
  factory.available = false;
  const { router } = await makeRouter("native", factory);

  const policy = await router.handleRuntimeMessage({ type: "vault:getCapturePolicy" }, pageSender());
  assert.equal(policy.ok && policy.result.allowed, false);
  const refused = await router.handleRuntimeMessage(
    {
      type: "vault:stashCapture",
      capture: { title: "GitHub", username: "octocat", password: SECRET },
    },
    pageSender(),
  );
  assert.equal(refused.ok, false);
});
