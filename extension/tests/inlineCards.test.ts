import assert from "node:assert/strict";
import test, { type TestContext } from "node:test";
import { setImmediate } from "node:timers/promises";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import type { NativeClient } from "../src/bridge/nativeClient.ts";
import { handleCardMessage } from "../src/content/cardFill.ts";
import { ContentController } from "../src/content/controller.ts";
import type { RuntimeSender } from "../src/content/filler.ts";
import { showCardConsent } from "../src/cardConsent/view.ts";
import type { InlineCardMessage } from "../src/shared/card.ts";
import type { RuntimeRequest, RuntimeResponse } from "../src/shared/messages.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import type { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import type { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms } from "./testHelpers.ts";
import {
  installDomGlobals,
  MockDocument,
  MockElement,
  MockHTMLInputElement,
  MockKeyboardEvent,
} from "./content/domShim.ts";

const site = "https://checkout.example";
const bank = "https://checkout.example:8443";
const wallet = "https://pay.checkout.example";
const extensionId = "abcdefghijklmnopabcdefghijklmnop";
const getURL = (path: string) => "chrome-extension://" + extensionId + "/" + path;

const card = {
  number: "0000 0000 0000 4321",
  cardholderName: "Test Person",
  expMonth: "3",
  expYear: "2031",
  code: "987",
  brand: "Test",
};

const item: VaultItem = {
  id: "sample",
  name: "Daily",
  organizationId: null,
  folderId: null,
  cipherType: "card",
  favorite: false,
  notes: "private notes",
  fields: [],
  login: null,
  secureNote: null,
  identity: null,
  card,
  reprompt: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

function listeners<T>() {
  const listeners = new Set<(value: T) => void>();
  return {
    addListener: (listener: (value: T) => void) => listeners.add(listener),
    removeListener: (listener: (value: T) => void) => listeners.delete(listener),
    fire(value: T) {
      for (const listener of listeners) {
        listener(value);
      }
    },
  };
}

class Visible {
  private readonly notify: (entries: object[]) => void;
  constructor(notify: (entries: object[]) => void) {
    this.notify = notify;
  }
  observe(target: MockElement) {
    const isVisible = !target.hasAttribute("data-occluded");
    queueMicrotask(() => this.notify([{ target, isVisible, isIntersecting: true, intersectionRatio: 1 }]));
  }
  disconnect() {}
}

async function waitFor(predicate: () => boolean): Promise<void> {
  const deadline = Date.now() + 2000;
  while (!predicate()) {
    assert.ok(Date.now() < deadline, "Expected the card action to finish");
    await new Promise((resolve) => setTimeout(resolve, 2));
  }
  await setImmediate();
}

async function setup(t: TestContext, origins = [site, site, site], anchorKind = "cc-number") {
  const restore = installDomGlobals();
  const globals = globalThis as Record<string, unknown>;
  const saved = {
    document: globals.document,
    chrome: globals.chrome,
    IntersectionObserver: globals.IntersectionObserver,
  };
  const popup = {
    id: 0, documentId: "", focused: false, type: "popup",
    tab: { id: 0, windowId: 0, active: true, url: "" },
  };
  const controls: MockHTMLInputElement[] = [];
  const docs = origins.map((origin, index) => {
    const doc = new MockDocument();
    Object.assign(doc, { defaultView: { origin }, visibilityState: "visible", hasFocus: () => !popup.focused });
    Object.assign(doc.location, { origin, href: origin + "/payment/" + index });
    const input = doc.createElement("input") as MockHTMLInputElement;
    input.setAttribute("autocomplete", ["cc-name", anchorKind, "cc-exp", "cc-csc"][index] ?? "cc-type");
    controls.push(doc.body.appendChild(input));
    return doc;
  });
  const frames = docs.map((doc, frameId) => ({
    frameId,
    parentFrameId: frameId ? 0 : -1,
    url: doc.location.href,
    documentId: "document-" + frameId,
    documentLifecycle: "active",
    errorOccurred: false,
  }));
  const tab = { id: 12, url: frames[0]!.url, windowId: 23, active: true };
  function sender(index: number) {
    const frame = frames[index]!;
    return {
      id: extensionId,
      tab: { ...tab },
      frameId: index,
      documentId: frame.documentId,
      url: frame.url,
      origin: origins[index],
    };
  }
  const vault: VaultStatus = {
    status: "unlocked",
    transport: "wasm",
    email: "test@example.com",
    baseUrl: "https://vault.example",
    canUnlockWithBiometrics: false,
    nativeAvailable: false,
    version: null,
    lastSyncAt: null,
  };
  const current = structuredClone(item);
  const spare = { ...item, id: "spare", name: "Travel", favorite: true, card: { ...card, number: "0000000000008765" } };
  const guarded = { ...item, id: "guarded", name: "Protected", reprompt: 1 };
  const reads: string[] = [];
  const hooks: {
    beforeReceive?: () => Promise<void>;
    senderChange?: Record<string, unknown>;
    lateConnect?: boolean;
    empty?: boolean;
  } = {};
  const recorded: string[] = [];
  const settingsStore = new SettingsStore(new MemoryStorageArea());
  await settingsStore.save({ transportPreference: "wasm", showInlineMenu: true });
  const router = new VaultRouter({
    nativeClient: {
      isAvailable: async () => false,
      withUserActivity() { return this; },
      onHostEvent() {},
    } as unknown as NativeClient,
    standaloneVault: {
      getStatus: async () => ({ ...vault }),
      lock() { vault.status = "locked"; },
      signOut() { vault.status = "signedOut"; },
      async searchItems(query: string, uri: string | undefined, deleted: boolean) {
        assert.deepEqual([query, uri, deleted], ["", undefined, false]);
        if (hooks.empty) {
          return [];
        }
        return [
          { ...spare, score: 2000 },
          { ...item, id: "login", cipherType: "login", score: 5000 },
          { ...item, id: "trash", deletedDate: "2026-01-01", score: 4000 },
          { ...current, score: 1500 },
          { ...guarded, score: 0 },
        ];
      },
      async getItem(id: string, options: { recordUsage?: boolean; includeDeleted?: boolean }) {
        reads.push(id);
        assert.ok(!options.includeDeleted);
        if (options.recordUsage) {
          recorded.push(id);
        }
        const match = [spare, current].find((entry) => entry.id === id);
        assert.ok(match);
        return structuredClone(match);
      },
    } as unknown as StandaloneVault,
    wasmClient: {} as WasmClient,
    alarms: new MockAlarms(),
    settingsStore,
    runtimeIdentity: { id: extensionId, baseUrl: getURL("") },
  });
  const requests: RuntimeRequest[] = [];
  const replies: Array<{ frame: number; type: string; response: RuntimeResponse }> = [];
  const pushes: Array<{ frameId: number; documentId: string; message: InlineCardMessage }> = [];
  const delivered = () => replies.filter(({ response, type }) =>
    type === "vault:receiveInlineCard" && response.ok && Array.isArray(response.result) && response.result.length,
  );
  const runtime = (frame: number) => (async (message: RuntimeRequest) => {
    requests.push(message);
    const response = await router.handleRuntimeMessage(message, sender(frame));
    replies.push({ frame, type: message.type, response });
    return response;
  }) as RuntimeSender;
  const navigation = listeners<{ tabId: number; frameId: number }>();
  const activated = listeners<{ tabId: number; windowId: number }>();
  const removed = listeners<number>();
  const connected = listeners<unknown>();
  const choosers: MockDocument[] = [];
  const previews: unknown[] = [];
  const prompts: MockDocument[] = [];
  const closed: number[] = [];
  let answer = (_value: unknown) => {};
  let dismiss = () => {};
  globals.IntersectionObserver = Visible;
  globals.chrome = {
    runtime: {
      id: extensionId,
      getURL,
      onConnect: connected,
      async getContexts({ documentIds }: { documentIds: string[] }) {
        if (!documentIds.includes(popup.documentId)) {
          return [];
        }
        return [{
          tabId: popup.tab.id, windowId: popup.id, frameId: 0, documentUrl: popup.tab.url,
          documentId: popup.documentId,
        }];
      },
    },
    webNavigation: {
      getAllFrames: async () => structuredClone(frames),
      onBeforeNavigate: navigation,
      onCommitted: navigation,
      onHistoryStateUpdated: navigation,
      onReferenceFragmentUpdated: navigation,
    },
    tabs: {
      query: async () => [popup.focused ? { ...popup.tab } : { ...tab }],
      onDetached: listeners<number>(),
      onActivated: activated,
      onRemoved: listeners<number>(),
      async sendMessage(tabId: number, message: InlineCardMessage, target: { frameId: number; documentId: string }) {
        assert.equal(tabId, tab.id);
        const { frameId, documentId } = target;
        assert.equal(frames[frameId]?.documentId, documentId);
        pushes.push({ ...target, message });
        if (message.type === "content:inlineCard") {
          await hooks.beforeReceive?.();
        }
        return handleCardMessage(docs[frameId] as unknown as Document, message, runtime(frameId));
      },
    },
    windows: {
      onRemoved: removed,
      async get(id: number, options: { populate: boolean }) {
        assert.equal(id, popup.id);
        assert.equal(options.populate, true);
        return { id, focused: popup.focused, type: popup.type, tabs: [{ ...popup.tab }] };
      },
      async create({ url, type, focused }: { url: string; type: string; focused: boolean }) {
        assert.equal(type, "popup");
        assert.equal(focused, true);
        assert.equal(new URL(url).pathname, "/cardConsent.html");
        const doc = new MockDocument();
        choosers.push(doc);
        const id = 100 + choosers.length;
        const popupTab = { id: id + 100, windowId: id, active: true, url };
        Object.assign(popup, { id, focused, tab: popupTab, documentId: "chooser-" + id });
        Object.assign(doc, { visibilityState: "visible", hasFocus: () => popup.id === id && popup.focused });
        const onDisconnect = listeners<void>();
        const answers = listeners<unknown>();
        const questions = listeners<unknown>();
        answer = answers.fire;
        dismiss = () => {
          popup.focused = false;
          onDisconnect.fire();
          removed.fire(id);
        };
        globals.document = doc;
        const client = { onMessage: questions, postMessage: answers.fire, onDisconnect, disconnect: dismiss };
        showCardConsent(client as unknown as chrome.runtime.Port);
        activated.fire({ windowId: id, tabId: popupTab.id });
        const connect = () => connected.fire({
          name: "card-consent",
          sender: {
            id: extensionId, url, origin: getURL("").slice(0, -1), tab: { ...popupTab }, frameId: 0,
            documentId: "chooser-" + id, documentLifecycle: "active", ...hooks.senderChange,
          },
          onMessage: answers,
          postMessage(message: unknown) {
            questions.fire(message);
            if (doc.querySelector(".card-confirm")) {
              prompts.push(doc);
            } else {
              previews.push(message);
            }
          },
          onDisconnect,
          disconnect: () => {},
        });
        if (hooks.lateConnect) {
          setTimeout(connect, 0);
        } else {
          connect();
        }
        return { id, tabs: [{ ...popupTab }] };
      },
      async remove(id: number) {
        closed.push(id);
        if (id === popup.id) {
          popup.focused = false;
        }
        removed.fire(id);
      },
    },
  };
  const doc = docs[1]!;
  const controller = new ContentController({ doc: doc as unknown as Document, sendRuntimeMessage: runtime(1) });
  await controller.start();
  t.after(() => {
    controller.destroy();
    Object.assign(globals, saved);
    restore();
  });
  async function menu() {
    const prior = replies.length;
    popup.focused = false;
    controls[1]!.focus();
    await waitFor(() => replies.slice(prior).some(({ type }) => type === "vault:inlineCards"));
    const dropdown = controller["dropdown"];
    assert.ok(dropdown.isOpen());
    assert.equal(dropdown.getHostElement()?.shadowRoot, null);
    const shadow = dropdown.getShadowRoot()!;
    const rows = Array.from(shadow.querySelectorAll('[role="option"]')) as unknown as MockElement[];
    assert.equal(rows.length, 1);
    assert.equal(rows[0]!.textContent, "Choose a payment cardOpen Real Coffee");
    return rows;
  }
  const completed = () => replies.filter(({ type }) => type === "vault:chooseInlineCard").length;
  async function finish() {
    const expected = requests.filter(({ type }) => type === "vault:chooseInlineCard").length;
    assert.ok(expected > 0);
    await waitFor(() => completed() === expected);
  }
  async function open(entry?: MockElement) {
    const row = entry ?? (await menu())[0]!;
    const opened = choosers.length;
    row.userClick();
    await waitFor(() => choosers.length > opened && !!choosers.at(-1)?.querySelector(".card-select"));
    return choosers.at(-1)!.querySelectorAll(".card-select");
  }
  async function select(index = 0) {
    const rows = await open();
    const prior = completed();
    const opened = prompts.length;
    rows[index]!.userClick();
    await waitFor(() => prompts.length > opened || completed() > prior);
  }
  function consent() {
    const doc = prompts.at(-1)!;
    const choices = doc.querySelectorAll(".card-recipient");
    const origins = doc.querySelectorAll(".card-origin").map((el) => el.textContent);
    const confirm = doc.querySelector(".card-confirm")!;
    const cancel = doc.querySelector(".card-cancel")!;
    function choose(index: number) {
      const choice = choices[index]!;
      Object.assign(choice, { checked: true });
      choice.userClick();
    }
    return { confirm, cancel, choose, origins, choices };
  }
  return {
    controller, router, prompts, requests, replies, reads, recorded, vault, current, sender, hooks, frames, tab,
    delivered, controls, docs, pushes, consent, menu, select, finish, dismiss: () => dismiss(),
    popup, choosers, previews, open, closed, answer: (value: unknown) => answer(value),
    navigate: () => navigation.fire({ tabId: tab.id, frameId: 0 }),
  };
}

test("a generic action opens the chooser without card metadata, a selection or delivery", async (t) => {
  const page = await setup(t);
  const entries = await page.menu();
  const list = page.replies.find((reply) => reply.type === "vault:inlineCards")!.response;
  assert.ok(list.ok);
  const result = list.result as { menu: string };
  assert.deepEqual(Object.keys(result), ["menu"]);
  assert.equal(typeof result.menu, "string");
  assert.equal(page.reads.length, 0);
  assert.equal(page.choosers.length, 0);
  entries[0]!.click();
  page.controls[1]!.dispatchEvent(new MockKeyboardEvent("keydown", { key: "Enter", bubbles: true, isTrusted: true }));
  await setImmediate();
  assert.equal(page.requests.some(({ type }) => type === "vault:chooseInlineCard"), false);
  assert.deepEqual(page.recorded, []);
  assert.deepEqual(page.delivered(), []);
  assert.equal(page.choosers.length, 0);
  const rows = await page.open(entries[0]);
  const request = page.requests.find(({ type }) => type === "vault:chooseInlineCard");
  assert.deepEqual(request, { type: "vault:chooseInlineCard", menu: result.menu });
  assert.equal(page.choosers.length, 1);
  assert.equal(page.choosers[0]!.querySelector(".card-origin")!.textContent, site);
  assert.deepEqual(page.previews, [{
    topOrigin: site,
    cards: [
      { name: "Daily", lastFour: "4321" },
      { name: "Travel", lastFour: "8765" },
      { name: "Protected", lastFour: null, reprompt: true },
    ],
  }]);
  assert.equal(rows.length, 3);
  assert.match(rows[0]!.textContent, /^Daily\D*4321$/);
  assert.match(rows[1]!.textContent, /^Travel\D*8765$/);
  assert.ok(rows[2]!.textContent.includes("Protected"));
  assert.match(rows[2]!.textContent, /toolbar popup/);
  assert.ok(!page.reads.includes("guarded"));
  assert.deepEqual(page.delivered(), []);
  assert.equal(page.pushes.some(({ message }) => message.type === "content:inlineCard"), false);
  assert.deepEqual(page.controls.map((control) => control.value), ["", "", ""]);
  rows[0]!.click();
  await setImmediate();
  assert.deepEqual(page.recorded, []);
  assert.deepEqual(page.delivered(), []);
  assert.deepEqual(page.closed, []);
  rows[0]!.userClick();
  await page.finish();
  assert.equal(page.prompts.length, 0);
  assert.deepEqual(page.closed, [page.popup.id]);
  assert.deepEqual(page.controls.map((control) => control.value), [card.cardholderName, "0000000000004321", "03/31"]);
  assert.equal(page.controller.getToastMessage(), "Filled 3 fields");
  assert.deepEqual(page.recorded, [item.id]);
  for (const { frame, response } of page.delivered()) {
    assert.ok(response.ok);
    const fields = response.result as Array<{ kind: string }>;
    assert.deepEqual(fields.map(({ kind }) => kind), [["cc-name", "cc-number", "cc-exp"][frame]]);
  }
  assert.deepEqual(page.delivered().map(({ frame }) => frame).sort(), [0, 1, 2]);
  assert.ok(page.pushes.every(({ message }) => !("fields" in message)));
});

test("a protected card sends the user to the toolbar without reading or filling it", async (t) => {
  const page = await setup(t);
  await page.select(2);
  assert.match(page.controller.getToastMessage()!, /toolbar popup/);
  assert.deepEqual(page.delivered(), []);
  assert.deepEqual(page.recorded, []);
  assert.ok(!page.reads.includes("guarded"));
});

test("cross-origin recipients are opt-in per fill, including the clicked frame", async (t) => {
  const page = await setup(t, [site, bank, site, wallet]);
  await page.select();
  const prompt = page.consent();
  assert.deepEqual(prompt.origins, [site, bank, wallet]);
  assert.deepEqual(page.delivered(), []);
  prompt.choose(0);
  prompt.confirm.click();
  await setImmediate();
  assert.deepEqual(page.delivered(), []);
  page.controls[1]!.focus();
  prompt.confirm.userClick();
  await page.finish();
  assert.deepEqual(page.delivered().map(({ frame }) => frame).sort(), [0, 1, 2]);
  assert.deepEqual(page.controls.map((control) => control.value), [card.cardholderName, "0000000000004321", "03/31", ""]);
  assert.equal(page.controller.getToastMessage(), "Filled 3 fields");
  await page.select();
  assert.equal(page.prompts.length, 2);
  assert.equal(page.choosers.length, 2);
  assert.equal(page.prompts[1], page.choosers[1]);
  const again = page.consent();
  assert.ok(again.choices.every((choice) => !(choice as unknown as HTMLInputElement).checked));
  prompt.confirm.userClick();
  again.confirm.userClick();
  await page.finish();
  assert.deepEqual(page.delivered().map(({ frame }) => frame).sort(), [0, 0, 1, 2, 2]);
  assert.equal(page.controller.getToastMessage(), "Filled 2 fields");
});

for (const change of [
  "cancel", "dismiss", "tab", "navigate back", "top document", "other document", "ambiguous", "opaque",
  "lock", "sign out", "lock and unlock", "account", "changed card", "trashed", "reprompt", "other selection", "hidden anchor",
]) {
  test("pending card approval is invalid after " + change, async (t) => {
    const page = await setup(t, [site, site, bank, wallet]);
    await page.select();
    const prompt = page.consent();
    prompt.choose(0);
    switch (change) {
      case "cancel":
        prompt.cancel.userClick();
        break;
      case "dismiss":
        page.dismiss();
        break;
      case "tab":
        page.tab.id++;
        break;
      case "navigate back":
        page.navigate();
        break;
      case "top document":
        page.frames[0]!.documentId = "replacement";
        break;
      case "other document":
        page.frames[3]!.documentId = "replacement";
        break;
      case "ambiguous":
        page.frames.push({ ...page.frames[2]!, url: wallet + "/" });
        break;
      case "opaque":
        Object.assign(page.docs[2]!, { defaultView: { origin: "null" } });
        break;
      case "lock":
        await page.router.lock();
        break;
      case "sign out":
        await page.router.signOut();
        break;
      case "lock and unlock":
        await page.router.lock();
        page.vault.status = "unlocked";
        break;
      case "account":
        page.vault.email = "different@example.com";
        break;
      case "trashed":
        page.current.deletedDate = "2026-01-01";
        break;
      case "changed card":
        page.current.card!.code = "654";
        break;
      case "reprompt":
        page.current.reprompt = 1;
        break;
      case "other selection": {
        const doc = page.docs[1]!;
        const other = doc.createElement("input") as MockHTMLInputElement;
        other.setAttribute("autocomplete", "cc-exp-year");
        page.controls[1] = doc.body.appendChild(other);
        await page.select(2);
        break;
      }
      case "hidden anchor":
        page.controls[1]!.style.display = "none";
        break;
    }
    prompt.confirm.userClick();
    await page.finish();
    assert.deepEqual(page.delivered(), []);
    assert.equal(page.pushes.some(({ message }) => message.type === "content:inlineCard"), false);
    assert.deepEqual(page.controls.map((control) => control.value), ["", "", "", ""]);
  });
}

test("unknown and hidden recipients are excluded and only accepted writes count", async (t) => {
  const page = await setup(t, [site, site, bank, wallet]);
  Object.assign(page.docs[2]!, { defaultView: { origin: "null" } });
  page.controls[3]!.setAttribute("data-occluded", "true");
  page.controls[0]!.addEventListener("input", () => { page.controls[0]!.value = "Rejected"; });
  await page.select();
  assert.equal(page.prompts.length, 0);
  assert.deepEqual(page.delivered().map(({ frame }) => frame).sort(), [0, 1]);
  assert.equal(page.controller.getToastMessage(), "Filled 1 field");
});

test("a stale row, another document or a replayed selection cannot use this menu", async (t) => {
  const page = await setup(t);
  const stale = (await page.menu())[0]!;
  const row = (await page.menu())[0]!;
  stale.userClick();
  await setImmediate();
  assert.deepEqual(page.delivered(), []);
  const response = page.replies.filter(({ type }) => type === "vault:inlineCards").at(-1)!.response;
  assert.ok(response.ok);
  const menu = (response.result as { menu: string }).menu;
  const request = { type: "vault:chooseInlineCard", menu } as const;
  const obsolete = await page.router.handleRuntimeMessage({ type: "vault:fillInlineCard", menu, index: 1 }, page.sender(1));
  assert.equal(obsolete.ok, false);
  const indexed = await page.router.handleRuntimeMessage({ ...request, index: 1 }, page.sender(1));
  assert.equal(indexed.ok, false);
  await page.router.handleRuntimeMessage(request, page.sender(2));
  await page.router.handleRuntimeMessage(request, { ...page.sender(1), documentId: undefined });
  assert.deepEqual(page.delivered(), []);
  assert.equal(page.choosers.length, 0);
  const choices = await page.open(row);
  choices[1]!.userClick();
  await page.finish();
  assert.equal(page.controls[1]!.value, "0000000000008765");
  await page.router.handleRuntimeMessage(request, page.sender(1));
  assert.equal(page.delivered().length, 3);
});

test("lock and immediate unlock during final field visibility checks prevent delivery", async (t) => {
  const page = await setup(t);
  page.hooks.beforeReceive = async () => {
    await page.router.lock();
    page.vault.status = "unlocked";
  };
  await page.select();
  assert.deepEqual(page.delivered(), []);
  assert.equal(page.controls[1]!.value, "");
});

test("switching the selected card or page after display invalidates the click", async (t) => {
  const page = await setup(t);
  const rows = await page.open();
  page.current.card!.number = "1111111111114321";
  rows[0]!.userClick();
  await page.finish();
  assert.deepEqual(page.delivered(), []);
  const replacement = await page.open();
  page.frames[0]!.documentId = "replacement";
  replacement[0]!.userClick();
  await page.finish();
  assert.deepEqual(page.delivered(), []);
});

test("inline delivery cannot be claimed by another sender, replayed, or expanded to new fields", async (t) => {
  const page = await setup(t);
  let attempted = false;
  const results: RuntimeResponse[] = [];
  page.hooks.beforeReceive = async () => {
    if (attempted) {
      return;
    }
    attempted = true;
    const push = page.pushes.at(-1)!;
    assert.equal(push.message.type, "content:inlineCard");
    const request = { type: "vault:receiveInlineCard", delivery: push.message.delivery, fields: [] } as const;
    const caller = page.sender(push.frameId);
    for (const sender of [
      { ...caller, tab: { ...page.tab, id: 999 } },
      { ...caller, frameId: 999 },
      { ...caller, origin: "null" },
      { ...caller, documentId: "other" },
      { ...caller, frameId: undefined },
      { id: extensionId, url: getURL("popup.html") },
    ]) {
      results.push(await page.router.handleRuntimeMessage(request, sender));
    }
    const extra = page.docs[0]!.createElement("input");
    extra.setAttribute("autocomplete", "cc-csc");
    page.docs[0]!.body.appendChild(extra);
  };
  await page.select();
  assert.equal(results.length, 6);
  for (const result of results) {
    if (result.ok) {
      assert.deepEqual(result.result, []);
    }
  }
  assert.equal(page.controller.getToastMessage(), "Filled 3 fields");
  const released = page.replies.find(({ type, frame }) => type === "vault:receiveInlineCard" && frame === 0)!;
  assert.ok(released.response.ok);
  assert.equal((released.response.result as unknown[]).length, 1);
  const request = page.requests.find(({ type }) => type === "vault:receiveInlineCard")!;
  const replay = await page.router.handleRuntimeMessage(request, page.sender(0));
  assert.ok(replay.ok);
  assert.deepEqual(replay.result, []);
});

test("mask payment details pasted into a card name and compare card content independently of key order", async (t) => {
  const page = await setup(t);
  page.current.name = "Daily " + card.number + " 03/2031 " + card.code;
  const rows = await page.open();
  const label = rows[0]!.textContent;
  assert.ok(label.includes("Daily"));
  assert.ok(label.endsWith("4321"));
  assert.doesNotMatch(label, /0000|03\/2031|987/);
  page.current.card = {
    brand: card.brand,
    code: card.code,
    expMonth: card.expMonth,
    expYear: card.expYear,
    number: card.number,
    cardholderName: card.cardholderName,
  };
  rows[0]!.userClick();
  await page.finish();
  assert.equal(page.controller.getToastMessage(), "Filled 3 fields");
});

test("a new reprompt requirement takes precedence over origin consent", async (t) => {
  const page = await setup(t, [site, bank, site]);
  const rows = await page.open();
  page.current.reprompt = 1;
  rows[0]!.userClick();
  await page.finish();
  assert.equal(page.prompts.length, 0);
  assert.deepEqual(page.delivered(), []);
  assert.match(page.controller.getToastMessage()!, /toolbar popup/);
});

test("a late chooser connection receives the same one-shot selection", async (t) => {
  const page = await setup(t);
  page.hooks.lateConnect = true;
  const rows = await page.open();
  rows[1]!.userClick();
  rows[0]!.userClick();
  await page.finish();
  assert.equal(page.controls[1]!.value, "0000000000008765");
  assert.deepEqual(page.recorded, ["spare"]);
  assert.equal(page.delivered().length, 3);
  assert.deepEqual(page.closed, [page.popup.id]);
});

test("only the created extension window receives card previews", async (t) => {
  const page = await setup(t);
  for (const sender of [
    { tab: { id: 999, windowId: 999 } },
    { frameId: 1 },
    { documentId: undefined },
    { origin: "null" },
    { url: getURL("popup.html") },
    { id: "different" },
  ]) {
    page.hooks.senderChange = sender;
    const entries = await page.menu();
    const count = page.choosers.length;
    entries[0]!.userClick();
    await waitFor(() => page.choosers.length > count);
    page.navigate();
    await page.finish();
    assert.deepEqual(page.previews, []);
    assert.deepEqual(page.delivered(), []);
  }
});

for (const change of [
  "cancel", "close", "window", "tab", "chooser document", "url", "focus", "navigation", "expiration", "lock and unlock",
  "sign out", "another fill", "wrong answer", "stale field",
]) {
  test("the chooser cannot authorize a selection after " + change, async (t) => {
    const page = await setup(t);
    const rows = await page.open();
    switch (change) {
      case "cancel":
        page.choosers[0]!.querySelector(".card-cancel")!.userClick();
        break;
      case "close":
        page.dismiss();
        break;
      case "window":
        page.popup.type = "normal";
        break;
      case "tab":
        page.popup.tab.id++;
        break;
      case "chooser document":
        page.popup.documentId = "replacement";
        break;
      case "url":
        page.popup.tab.url = getURL("popup.html");
        break;
      case "focus":
        page.popup.focused = false;
        rows[0]!.userClick();
        await setImmediate();
        assert.deepEqual(page.closed, []);
        page.dismiss();
        break;
      case "navigation":
        page.navigate();
        break;
      case "expiration":
        t.mock.method(Date, "now", () => new Date().getTime() + 61_000);
        break;
      case "lock and unlock":
        await page.router.lock();
        page.vault.status = "unlocked";
        break;
      case "sign out":
        await page.router.signOut();
        break;
      case "another fill":
        await page.router.handleRuntimeMessage({ type: "vault:getStatus", cardFill: true }, {
          id: extensionId, url: getURL("popup.html"),
        });
        break;
      case "wrong answer":
        page.answer([bank]);
        break;
      case "stale field":
        page.controls[1]!.blur();
        break;
    }
    rows[0]!.userClick();
    await page.finish();
    assert.deepEqual(page.recorded, []);
    assert.deepEqual(page.delivered(), []);
    assert.equal(page.pushes.some(({ message }) => message.type === "content:inlineCard"), false);
    assert.deepEqual(page.controls.map((control) => control.value), ["", "", ""]);
  });
}

test("the original field must still have focus when a delivery is claimed", async (t) => {
  const page = await setup(t);
  page.hooks.beforeReceive = async () => { page.controls[1]!.blur(); };
  await page.select();
  assert.deepEqual(page.delivered(), []);
  assert.deepEqual(page.recorded, []);
});

test("the generic entry is identical for an empty vault", async (t) => {
  const page = await setup(t);
  page.hooks.empty = true;
  const entries = await page.menu();
  entries[0]!.userClick();
  await waitFor(() => page.previews.length > 0);
  assert.deepEqual(page.previews, [{ topOrigin: site, cards: [] }]);
  assert.equal(page.choosers[0]!.querySelector(".card-select"), null);
  assert.match(page.choosers[0]!.body.textContent, /No saved payment cards/);
  page.choosers[0]!.querySelector(".card-cancel")!.userClick();
  await page.finish();
  assert.deepEqual(page.delivered(), []);
});

test("a closed chooser cannot complete an in-flight answer", async (t) => {
  const page = await setup(t);
  const rows = await page.open();
  rows[0]!.userClick();
  page.dismiss();
  await page.finish();
  assert.deepEqual(page.delivered(), []);
  assert.deepEqual(page.recorded, []);
});

test("an unlisted origin invalidates the entire consent response", async (t) => {
  const page = await setup(t, [site, site, bank]);
  await page.select();
  assert.deepEqual(page.consent().origins, [site, bank]);
  page.answer([bank, wallet]);
  await page.finish();
  assert.deepEqual(page.delivered(), []);
  assert.deepEqual(page.recorded, []);
});
