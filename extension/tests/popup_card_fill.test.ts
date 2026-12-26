import assert from "node:assert/strict";
import test, { type TestContext } from "node:test";
import { setImmediate } from "node:timers/promises";
import { detectForms } from "../src/content/formDetector.ts";
import { createChromePopupEnvironment } from "../src/popup/chromeEnv.ts";
import { PopupController } from "../src/popup/controller.ts";
import { renderVaultView } from "../src/popup/views/vaultView.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import {
  installDomGlobals,
  MockDocument,
  MockElement,
  MockHTMLInputElement,
  MockHTMLSelectElement,
} from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const status: VaultStatus = {
  status: "unlocked",
  transport: "wasm",
  nativeAvailable: false,
  email: "test@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

const card = {
  number: "0000000000000000",
  cardholderName: "Example Holder",
  code: "000",
  expMonth: "3",
  expYear: "2031",
  brand: "Mastercard",
};

const item: VaultItem = {
  id: "sample-card",
  organizationId: null,
  folderId: null,
  cipherType: "card",
  name: "Test card",
  notes: "private sample notes",
  favorite: false,
  reprompt: null,
  fields: [],
  login: null,
  secureNote: null,
  card,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

function input(doc: MockDocument, attrs: Record<string, string>): MockHTMLInputElement {
  const field = doc.createElement("input") as MockHTMLInputElement;
  for (const [name, value] of Object.entries(attrs)) {
    field.setAttribute(name, value);
  }
  return doc.body.appendChild(field);
}

function addOption(doc: MockDocument, field: MockHTMLSelectElement, value: string, label: string) {
  const option = doc.createElement("option");
  option.setAttribute("value", value);
  option.textContent = label;
  return field.appendChild(option);
}

function select(doc: MockDocument, autocomplete: string, value: string, label: string) {
  const field = doc.createElement("select") as MockHTMLSelectElement;
  field.setAttribute("autocomplete", autocomplete);
  addOption(doc, field, value, label);
  return doc.body.appendChild(field);
}

class VisibilityObserver {
  private readonly callback: (entries: object[]) => void;

  constructor(callback: (entries: object[]) => void, options: { trackVisibility: boolean; delay: number }) {
    assert.equal(options.trackVisibility, true);
    assert.ok(options.delay >= 100);
    this.callback = callback;
  }

  observe(target: MockElement): void {
    const isVisible = !target.hasAttribute("data-occluded");
    queueMicrotask(() => this.callback([{ target, isVisible, isIntersecting: true, intersectionRatio: 1 }]));
  }

  disconnect(): void {}
}

type Listener = (
  message: unknown,
  sender: chrome.runtime.MessageSender,
  respond: (answer: unknown) => void,
) => boolean;

const extensionId = "abcdefghijklmnopabcdefghijklmnop";
const getURL = (path: string) => "chrome-extension://" + extensionId + "/" + path;
const popup = { id: extensionId, url: getURL("popup.html") };
let frameSerial = 0;

const checkoutOrigin = "https://checkout.example";
const provider = "https://checkout.example:8443";
const otherProvider = "https://pay.checkout.example";

async function checkout(t: TestContext, docs: MockDocument[], selected = item, origins: string[] = []) {
  const restore = installDomGlobals();
  const globals = globalThis as Record<string, unknown>;
  const previous = {
    chrome: globals.chrome,
    document: globals.document,
    IntersectionObserver: globals.IntersectionObserver,
  };
  t.after(() => {
    Object.assign(globals, previous);
    restore();
  });
  const frames = docs.map((doc, index) => {
    const url = (origins[index] ?? checkoutOrigin) + "/payment/" + index;
    const origin = new URL(url).origin;
    Object.assign(doc.location, { href: url, origin });
    Object.assign(doc, { defaultView: { origin } });
    return {
      frameId: index * 11,
      parentFrameId: index ? 0 : -1,
      url,
      documentId: "document-" + index,
      documentLifecycle: "active",
      errorOccurred: false,
    };
  });
  const tab = { id: 7, url: frames[0]!.url };
  const listeners = new Map<string, Listener>();
  type Target = { frameId: number; documentId: string };
  const sends: Array<Target & { message: Record<string, unknown> }> = [];
  const hooks: { onStatus?: () => void; latest?: VaultItem; afterConsent?: VaultItem } = {};
  const mock = createMockPopupEnv({
    status,
    items: [selected],
    onMessage(request) {
      if (request.type === "vault:getStatus") {
        hooks.onStatus?.();
      }
      if (request.type === "vault:verifyMasterPassword" || request.type === "vault:getItem") {
        if (request.masterPassword === "wrong") {
          return { ok: false, error: { code: "authFailed", message: "Rejected" } };
        }
        if (request.type === "vault:verifyMasterPassword") {
          return { ok: true, result: { verified: true } };
        }
        if (!request.recordUsage && hooks.afterConsent) {
          return { ok: true, result: { item: hooks.afterConsent } };
        }
        if (request.recordUsage && hooks.latest) {
          return { ok: true, result: { item: hooks.latest } };
        }
        if (request.recordUsage && selected.reprompt && !request.masterPassword) {
          return { ok: false, error: { code: "repromptRequired", message: "Verification required" } };
        }
      }
      return undefined;
    },
  });
  let documentId = "";
  globals.IntersectionObserver = VisibilityObserver;
  type Navigation = (details: { tabId: number; frameId: number }) => void;
  const watchers = new Set<Navigation>();
  const navigation = {
    addListener: (listener: Navigation) => watchers.add(listener),
    removeListener: (listener: Navigation) => watchers.delete(listener),
  };
  function navigate(frameId: number) {
    for (const listener of watchers) {
      listener({ tabId: tab.id, frameId });
    }
  }
  globals.chrome = {
    runtime: {
      id: extensionId,
      getURL,
      sendMessage: mock.env.sendRuntimeMessage,
      onMessage: {
        addListener(listener: Listener) {
          listeners.set(documentId, listener);
        },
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
      query: async () => [{ ...tab }],
      sendMessage(tabId: number, message: Record<string, unknown>, target: Target) {
        assert.equal(tabId, 7);
        sends.push({ frameId: target.frameId, documentId: target.documentId, message });
        const listener = listeners.get(target.documentId);
        if (!listener) {
          throw new Error("Missing document");
        }
        return new Promise((resolve) => {
          if (!listener(message, popup, resolve)) {
            resolve(undefined);
          }
        });
      },
    },
  };
  for (const [index, doc] of docs.entries()) {
    globals.document = Object.assign(doc, { readyState: "loading", visibilityState: "visible" });
    documentId = frames[index]!.documentId;
    await import("../src/content/index.ts?frame=" + frameSerial++);
  }
  globals.document = new MockDocument();
  const controller = new PopupController(createChromePopupEnvironment());
  await controller.initialize();
  await controller.setActiveViewTab("vault");
  await controller.openItemDetail(item.id);
  if (selected.reprompt) {
    await controller.submitReprompt("accepted");
  }
  function fillButton() {
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    return view.querySelector(".detail-fill");
  }
  async function clickFill() {
    const button = fillButton();
    assert.ok(button, "Fill should be available");
    button.userClick();
    await setImmediate();
  }
  const fills = () => sends.filter((send) => send.message.type === "content:fillCard");
  function consent() {
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    const confirm = view.querySelector(".card-confirm");
    const cancel = view.querySelector(".card-cancel");
    assert.ok(confirm && cancel, "The popup must ask which origins to fill");
    const origins = view.querySelectorAll(".card-origin").map((label) => label.textContent);
    const choices = view.querySelectorAll(".card-recipient");
    function choose(index: number, checked = true) {
      const choice = choices[index]!;
      Object.assign(choice, { checked });
      choice.userClick();
    }
    return { confirm, cancel, origins, choices, choose };
  }
  return { controller, tab, frames, listeners, sends, fills, fillButton, clickFill, mock, hooks, consent, navigate, watchers };
}

test("one popup click fills three payment frames and sends only each document's requested field", async (t) => {
  const top = new MockDocument();
  const docs = [new MockDocument(), new MockDocument(), new MockDocument()];
  const number = input(docs[0]!, { autocomplete: "section-pay billing cc-number" });
  const expiry = input(docs[1]!, { autocomplete: "cc-exp", placeholder: "MM / YY" });
  const code = input(docs[2]!, { autocomplete: "cc-csc", type: "password" });
  const page = await checkout(t, [top, ...docs]);
  assert.equal(page.fills().length, 0);
  assert.ok(page.sends.every(({ message }) => Object.keys(message).sort().join() === "type,url"));
  page.fillButton()?.click();
  await setImmediate();
  assert.equal(page.fills().length, 0);
  assert.deepEqual([number.value, expiry.value, code.value], ["", "", ""]);
  await page.clickFill();
  assert.equal(page.controller.getState().cardConsent, null);
  assert.deepEqual([number.value, expiry.value, code.value], [card.number, "03/31", card.code]);
  assert.equal(page.controller.getState().notice?.kind, "success");
  assert.match(page.controller.getState().notice!.message, /\b3 fields\b/);
  const sends = page.fills();
  assert.deepEqual(sends.map((send) => send.documentId), ["document-1", "document-2", "document-3"]);
  for (const [index, { message }] of sends.entries()) {
    assert.deepEqual(Object.keys(message).sort(), ["fields", "type", "url"]);
    const fields = message.fields as Record<string, unknown>[];
    assert.equal(fields.length, 1);
    assert.deepEqual(Object.keys(fields[0]!).sort(), ["id", "kind", "value"]);
    assert.equal(fields[0]!.value, [card.number, "03/2031", card.code][index]);
  }
  assert.deepEqual(detectForms(docs[2] as unknown as Document), []);
});

test("discovery, recheck and fill target the same frame and document together", async (t) => {
  const top = new MockDocument();
  const child = new MockDocument();
  input(top, { autocomplete: "cc-name" });
  input(child, { autocomplete: "cc-csc" });
  const page = await checkout(t, [top, child]);
  await page.clickFill();
  const targets = page.sends.map(({ frameId, documentId, message }) => [message.type, frameId, documentId]);
  assert.deepEqual(targets, [
    ["content:cardFields", 0, "document-0"],
    ["content:cardFields", 11, "document-1"],
    ["content:cardFields", 0, "document-0"],
    ["content:cardFields", 11, "document-1"],
    ["content:fillCard", 0, "document-0"],
    ["content:fillCard", 11, "document-1"],
  ]);
});

test("all seven payment autocomplete tokens use the native setter and framework events", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const expiry = input(doc, { autocomplete: "cc-exp", maxlength: "7" });
  const month = input(doc, { autocomplete: "cc-exp-month" });
  const year = input(doc, { autocomplete: "cc-exp-year", maxlength: "2" });
  const code = input(doc, { autocomplete: "cc-csc" });
  const name = input(doc, { autocomplete: "cc-name" });
  const brand = select(doc, "cc-type", "issuer-2", "Master Card");
  const events: string[] = [];
  for (const field of [number, brand]) {
    for (const event of ["input", "change", "blur"]) {
      field.addEventListener(event, () => events.push(event));
    }
  }
  Object.defineProperty(number, "value", {
    get: Object.getOwnPropertyDescriptor(MockHTMLInputElement.prototype, "value")?.get,
    set: () => assert.fail("Used instance setter"),
  });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual(
    [number.value, expiry.value, month.value, year.value, code.value, name.value, brand.value],
    [card.number, "03/2031", "03", "31", card.code, card.cardholderName, "issuer-2"],
  );
  assert.deepEqual(events, ["input", "change", "blur", "input", "change", "blur"]);
  assert.match(page.controller.getState().notice!.message, /\b7 fields\b/);
});

test("a form without payment autocomplete uses name, id, placeholder, and associated labels", async (t) => {
  const doc = new MockDocument();
  const form = doc.body.appendChild(doc.createElement("form"));
  const number = form.appendChild(input(doc, { name: "creditCardNumber" }));
  const expiry = form.appendChild(input(doc, { placeholder: "MM/YYYY" }));
  const month = form.appendChild(input(doc, { name: "exp_month" }));
  const year = form.appendChild(input(doc, { id: "expirationYear", placeholder: "YYYY" }));
  const code = form.appendChild(input(doc, { id: "payment-cvc" }));
  const label = form.appendChild(doc.createElement("label"));
  label.textContent = "Name on card";
  const holder = label.appendChild(input(doc, {}));
  Object.assign(holder, { labels: [label] });
  const unrelated = input(doc, { name: "phone_number" });
  const otp = input(doc, { placeholder: "Security code", autocomplete: "one-time-code" });
  const page = await checkout(t, [doc], { ...item, card: { ...card, expYear: "31" } });
  await page.clickFill();
  assert.deepEqual(
    [number.value, expiry.value, month.value, year.value, code.value, holder.value],
    [card.number, "03/2031", "03", "2031", card.code, card.cardholderName],
  );
  assert.deepEqual([unrelated.value, otp.value], ["", ""]);
});

test("split expiry selects match numeric options and a brand without a matching option stays put", async (t) => {
  const doc = new MockDocument();
  const month = select(doc, "cc-exp-month", "3", "March");
  const year = select(doc, "cc-exp-year", "31", "2031");
  const brand = select(doc, "cc-type", "visa", "Visa");
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([month.value, year.value, brand.value], ["3", "31", ""]);
  assert.match(page.controller.getState().notice!.message, /\b2 fields\b/);
});

test("March uses its displayed month for zero-based and ordinary expiry selects", async (t) => {
  const doc = new MockDocument();
  const names = [
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
  ];
  const zeroBased = select(doc, "cc-exp-month", "", "Month");
  const ordinary = select(doc, "cc-exp-month", "", "Month");
  const numeric = select(doc, "cc-exp-month", "", "Month");
  for (const [index, name] of names.entries()) {
    addOption(doc, zeroBased, String(index), name);
    addOption(doc, ordinary, String(index + 1), name);
    addOption(doc, numeric, String(index), String(index + 1).padStart(2, "0"));
  }
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([zeroBased.value, ordinary.value, numeric.value], ["2", "3", "2"]);
  assert.equal(page.controller.getState().notice?.message, "Filled 3 fields");
});

test("a month number and name on the same option must agree", async (t) => {
  const doc = new MockDocument();
  const ordinary = select(doc, "cc-exp-month", "3", "03 - March");
  const zeroBased = select(doc, "cc-exp-month", "2", "Mar (03)");
  addOption(doc, zeroBased, "3", "Apr (04)");
  const conflicting = select(doc, "cc-exp-month", "3", "03 - April");
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([ordinary.value, zeroBased.value, conflicting.value], ["3", "2", ""]);
  assert.equal(page.controller.getState().notice?.message, "Filled 2 fields");
});

test("ambiguous, disabled and mismatched month options do not count as filled", async (t) => {
  const doc = new MockDocument();
  const duplicateMonth = select(doc, "cc-exp-month", "2", "March");
  addOption(doc, duplicateMonth, "3", "03");
  const duplicateKey = select(doc, "cc-exp-month", "3", "April");
  addOption(doc, duplicateKey, "3", "March");
  const unavailable = select(doc, "cc-exp-month", "3", "April");
  const march = addOption(doc, unavailable, "2", "March");
  Object.assign(march, { disabled: true });
  const mismatch = select(doc, "cc-exp-month", "3", "April");
  const months = [duplicateMonth, duplicateKey, unavailable, mismatch];
  for (const month of months) {
    addOption(doc, month, "1", "February");
    month.value = "1";
  }
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual(months.map((field) => field.value), ["1", "1", "1", "1"]);
  assert.equal(page.controller.getState().notice?.kind, "error");
});

test("hidden, obscured, disabled, readonly and non-payment fields cannot enable Fill", async (t) => {
  const doc = new MockDocument();
  input(doc, { autocomplete: "cc-number", type: "hidden" });
  input(doc, { autocomplete: "cc-csc" }).style.display = "none";
  input(doc, { autocomplete: "cc-exp", "data-occluded": "true" });
  input(doc, { autocomplete: "cc-name" }).disabled = true;
  input(doc, { autocomplete: "cc-name" }).readOnly = true;
  input(doc, { type: "search", name: "card_number" });
  input(doc, { name: "name" });
  const page = await checkout(t, [doc]);
  assert.ok(page.fillButton() === null);
  assert.equal(page.fills().length, 0);
});

test("payment inputs hidden or removed synchronously by the first input handler are skipped", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const expiry = input(doc, { autocomplete: "cc-exp" });
  const code = input(doc, { autocomplete: "cc-csc" });
  const name = input(doc, { autocomplete: "cc-name" });
  number.addEventListener("input", () => {
    expiry.style.opacity = "0";
    code.remove();
    name.autocomplete = "username";
  });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([number.value, expiry.value, code.value, name.value], [card.number, "", "", ""]);
  assert.match(page.controller.getState().notice!.message, /\b1 field\b/);
});

const guarded = { ...item, reprompt: 1 };

test("a reprompt card requires fresh authorization for Fill, including after viewing the detail", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const page = await checkout(t, [doc], guarded);
  await page.clickFill();
  assert.equal(page.controller.getState().reprompt?.itemId, item.id);
  assert.equal(page.fills().length, 0);
  await page.controller.submitReprompt("wrong");
  assert.ok(page.controller.getState().reprompt?.error);
  assert.equal(page.fills().length, 0);
  assert.equal(number.value, "");
  await page.controller.submitReprompt("accepted");
  assert.equal(page.controller.getState().reprompt, null);
  assert.equal(page.fills().length, 1);
  assert.equal(number.value, card.number);
});

for (const change of [
  "tab", "top document", "frame document", "frame ID", "navigation", "field", "cancel", "lock", "sign out",
]) {
  test("no card release after a change during verification: " + change, async (t) => {
    const doc = new MockDocument();
    const number = input(doc, { autocomplete: "cc-number" });
    const page = await checkout(t, [new MockDocument(), doc], guarded);
    await page.clickFill();
    assert.ok(page.controller.getState().reprompt);
    const verification = page.controller.submitReprompt("accepted");
    switch (change) {
      case "tab":
        page.tab.id++;
        break;
      case "top document":
        page.frames[0]!.documentId = "new-top";
        break;
      case "frame document":
        page.frames[1]!.documentId = "new-frame";
        break;
      case "frame ID":
        page.frames[1]!.frameId++;
        break;
      case "navigation":
        doc.location.href += "?step=confirm";
        break;
      case "field":
        number.remove();
        input(doc, { autocomplete: "cc-number" });
        break;
      case "cancel":
        page.controller.cancelReprompt();
        break;
      case "lock":
        page.mock.setStatus({ ...status, status: "locked" });
        break;
      case "sign out":
        await page.controller.signOut();
        break;
    }
    await verification;
    assert.equal(page.fills().length, 0);
    assert.equal(number.value, "");
  });
}

test("a missing target or document identity does not permit a frame broadcast", async (t) => {
  const doc = new MockDocument();
  input(doc, { autocomplete: "cc-csc" });
  const page = await checkout(t, [new MockDocument(), doc]);
  page.frames[1]!.documentId = "";
  await page.clickFill();
  assert.equal(page.fills().length, 0);
  assert.equal(page.controller.getState().notice?.kind, "error");
});

test("messages from a page or another extension cannot trigger card writes", async (t) => {
  const doc = new MockDocument();
  const code = input(doc, { autocomplete: "cc-csc" });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  const sent = page.fills()[0]!;
  const listener = page.listeners.get(sent.documentId)!;
  code.value = "";
  for (const sender of [
    { id: extensionId, url: doc.location.href, tab: { id: 7 } as chrome.tabs.Tab },
    { ...popup, id: "other-extension" },
    { ...popup, url: getURL("reprompt.html") },
  ]) {
    listener(sent.message, sender, () => {});
  }
  await setImmediate();
  assert.equal(code.value, "");
});

test("payment masks and month inputs use their requested date formats", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { placeholder: "•••• •••• •••• ••••" });
  const expiry = input(doc, { placeholder: "Expiry (MM/YY)" });
  const compact = input(doc, { placeholder: "MMYY" });
  const native = input(doc, { autocomplete: "cc-exp", type: "month" });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual(
    [number.value, expiry.value, compact.value, native.value],
    [card.number, "03/31", "0331", "2031-03"],
  );
});

test("other cards and login security codes are not payment fields", async (t) => {
  const doc = new MockDocument();
  input(doc, { name: "giftCardNumber" });
  input(doc, { id: "membership_card_number" });
  input(doc, { name: "card_number", placeholder: "Gift card number" });
  input(doc, { id: "login_otp", placeholder: "Security code" });
  const page = await checkout(t, [doc]);
  assert.ok(page.fillButton() === null);
});

test("authentication hints take precedence over a generic security code placeholder", async (t) => {
  const doc = new MockDocument();
  const code = input(doc, { name: "verification_code", placeholder: "Security code" });
  const page = await checkout(t, [doc]);
  const forms = detectForms(doc as unknown as Document);
  assert.equal(forms[0]?.kind, "totpStep");
  assert.equal(forms[0]?.totpField, code as unknown as HTMLInputElement);
  assert.ok(page.fillButton() === null);
});

test("only payment codes receive the card value alongside authentication fields", async (t) => {
  const doc = new MockDocument();
  const fields = [
    input(doc, { name: "verification_code", placeholder: "Security code" }),
    input(doc, { id: "auth-code", placeholder: "Security code", autocomplete: "off" }),
    input(doc, { name: "pin_code", placeholder: "Security code" }),
    input(doc, { "aria-label": "Two factor", placeholder: "Security code" }),
    input(doc, { name: "username", placeholder: "Security code" }),
    input(doc, { type: "password", placeholder: "Security code" }),
  ];
  const explicit = input(doc, { name: "verification_code", autocomplete: "cc-csc" });
  const inferred = input(doc, { placeholder: "Security code" });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.ok(fields.every((field) => field.value === ""));
  assert.deepEqual([explicit.value, inferred.value], [card.code, card.code]);
  const [form] = detectForms(doc as unknown as Document);
  assert.equal(form?.allFields.length, fields.length);
  assert.equal(page.controller.getState().notice?.message, "Filled 2 fields");
});

test("a lock during delivery prevents the receiving document from writing", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const page = await checkout(t, [doc]);
  const listener = page.listeners.get("document-0")!;
  page.listeners.set("document-0", (message, sender, respond) => {
    if ((message as { type: string }).type === "content:fillCard") {
      page.mock.setStatus({ ...status, status: "locked" });
    }
    return listener(message, sender, respond);
  });
  await page.clickFill();
  assert.equal(page.fills().length, 1);
  assert.equal(number.value, "");
  assert.equal(page.controller.getState().notice?.kind, "error");
});

test("a tab switch before the popup's final status reply cancels the dispatch", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const page = await checkout(t, [doc]);
  page.hooks.onStatus = () => {
    page.tab.id = 9;
  };
  await page.clickFill();
  assert.equal(page.fills().length, 0);
  assert.equal(number.value, "");
});

test("a field moved away by an input event must still pass the browser hit test", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const code = input(doc, { autocomplete: "cc-csc" });
  code.setRect({ left: 300 });
  Object.assign(doc, {
    elementFromPoint(x: number) {
      if (x < 0) {
        return null;
      }
      return x < 300 ? number : code;
    },
  });
  number.addEventListener("input", () => code.setRect({ left: -500 }));
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([number.value, code.value], [card.number, ""]);
});

test("an item that gains reprompt after its detail opens needs one successful verification to fill", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const page = await checkout(t, [doc]);
  page.hooks.latest = guarded;
  await page.clickFill();
  assert.ok(page.controller.getState().reprompt);
  assert.equal(page.fills().length, 0);
  await page.controller.submitReprompt("accepted");
  assert.equal(page.controller.getState().reprompt, null);
  assert.equal(number.value, card.number);
});

test("a different item or account cannot inherit a card click", async (t) => {
  const doc = new MockDocument();
  const number = input(doc, { autocomplete: "cc-number" });
  const page = await checkout(t, [doc]);
  page.hooks.latest = { ...item, id: "another-card" };
  await page.clickFill();
  assert.equal(page.fills().length, 0);
  page.hooks.latest = item;
  page.mock.setStatus({ ...status, email: "different@example.com" });
  await page.clickFill();
  assert.equal(page.fills().length, 0);
  assert.equal(number.value, "");
});

test("a combined expiry label and a split year label specify the year width", async (t) => {
  const doc = new MockDocument();
  const combined = input(doc, { "aria-label": "Expiration date (MM/YYYY)" });
  const year = input(doc, { "aria-label": "Expiration year (YY)" });
  const page = await checkout(t, [doc]);
  await page.clickFill();
  assert.deepEqual([combined.value, year.value], ["03/2031", "31"]);
});

test("only explicitly selected origins share this fill, with no approval on the next click", async (t) => {
  const docs = Array.from({ length: 5 }, () => new MockDocument());
  const holder = input(docs[1]!, { autocomplete: "cc-name" });
  const number = input(docs[2]!, { autocomplete: "cc-number" });
  const expiry = input(docs[3]!, { autocomplete: "cc-exp" });
  const code = input(docs[4]!, { autocomplete: "cc-csc" });
  const page = await checkout(t, docs, item, [checkoutOrigin, checkoutOrigin, provider, provider, otherProvider]);
  await page.clickFill();
  const prompt = page.consent();
  assert.deepEqual(prompt.origins, [checkoutOrigin, provider, otherProvider]);
  assert.equal(prompt.choices.length, 2);
  assert.equal(page.fills().length, 0);
  prompt.choose(0);
  prompt.choose(1);
  prompt.choose(1, false);
  prompt.confirm.click();
  await setImmediate();
  assert.equal(page.fills().length, 0);
  prompt.confirm.userClick();
  await setImmediate();
  assert.deepEqual(page.fills().map((fill) => fill.frameId), [11, 22, 33]);
  assert.deepEqual([holder.value, number.value, expiry.value, code.value], [card.cardholderName, card.number, "03/31", ""]);
  assert.equal(page.controller.getState().notice?.message, "Filled 3 fields");

  await page.clickFill();
  const next = page.consent();
  assert.deepEqual(next.origins, prompt.origins);
  assert.equal(next.choices.some((choice) => "checked" in choice && choice.checked), false);
  prompt.confirm.userClick();
  Object.assign(next.choices[0]!, { checked: true }).click();
  await setImmediate();
  assert.equal(page.fills().length, 3);
  next.confirm.userClick();
  await setImmediate();
  assert.deepEqual(page.fills().slice(3).map((fill) => fill.frameId), [11]);
  assert.equal(page.controller.getState().notice?.message, "Filled 1 field");
  assert.equal(page.watchers.size, 0);
});

test("cancelling the popup discards all choices and a late confirmation", async (t) => {
  const top = new MockDocument();
  const child = new MockDocument();
  input(top, { autocomplete: "cc-number" });
  input(child, { autocomplete: "cc-csc" });
  const page = await checkout(t, [top, child], item, [checkoutOrigin, provider]);
  await page.clickFill();
  const prompt = page.consent();
  prompt.choose(0);
  prompt.cancel.userClick();
  prompt.confirm.userClick();
  await setImmediate();
  assert.equal(page.controller.getState().cardConsent, null);
  assert.equal(page.controller.getState().busyAction, null);
  assert.equal(page.fills().length, 0);
  assert.equal(page.watchers.size, 0);
});

test("refusing every recipient on a cross-origin-only form never reports a write", async (t) => {
  const child = new MockDocument();
  input(child, { autocomplete: "cc-number" });
  const page = await checkout(t, [new MockDocument(), child], item, [checkoutOrigin, "http://checkout.example"]);
  await page.clickFill();
  const prompt = page.consent();
  assert.deepEqual(prompt.origins, [checkoutOrigin, "http://checkout.example"]);
  prompt.confirm.userClick();
  await setImmediate();
  assert.equal(page.fills().length, 0);
  assert.notEqual(page.controller.getState().notice?.kind, "success");
});

test("only verified cards ask for provider consent and only still visible fields count", async (t) => {
  const top = new MockDocument();
  const child = new MockDocument();
  const number = input(child, { autocomplete: "cc-number" });
  const code = input(child, { autocomplete: "cc-csc" });
  const page = await checkout(t, [top, child], guarded, [checkoutOrigin, provider]);
  await page.clickFill();
  assert.ok(page.controller.getState().reprompt);
  await page.controller.submitReprompt("wrong");
  assert.equal(page.controller.getState().cardConsent, null);
  const verified = page.controller.submitReprompt("accepted");
  await setImmediate();
  const prompt = page.consent();
  assert.equal(page.fills().length, 0);
  prompt.choose(0);
  code.style.display = "none";
  prompt.confirm.userClick();
  await verified;
  assert.deepEqual([number.value, code.value], [card.number, ""]);
  assert.equal(page.fills().length, 1);
  assert.deepEqual((page.fills()[0]!.message.fields as { kind: string }[]).map((field) => field.kind), ["cc-number"]);
  assert.equal(page.controller.getState().notice?.message, "Filled 1 field");
});

test("newly required verification discards a pending origin choice and asks again", async (t) => {
  const child = new MockDocument();
  const number = input(child, { autocomplete: "cc-number" });
  const page = await checkout(t, [new MockDocument(), child], item, [checkoutOrigin, provider]);
  await page.clickFill();
  const prompt = page.consent();
  prompt.choose(0);
  page.hooks.latest = guarded;
  page.hooks.afterConsent = guarded;
  prompt.confirm.userClick();
  await setImmediate();
  assert.equal(page.fills().length, 0);
  assert.ok(page.controller.getState().reprompt);
  const verified = page.controller.submitReprompt("accepted");
  await setImmediate();
  const next = page.consent();
  assert.equal(number.value, "");
  next.choose(0);
  next.confirm.userClick();
  await verified;
  assert.equal(number.value, card.number);
  assert.equal(page.fills().length, 1);
});

test("opaque top documents cannot authorize even a known payment provider", async (t) => {
  const top = new MockDocument();
  const child = new MockDocument();
  input(child, { autocomplete: "cc-number" });
  const page = await checkout(t, [top, child], item, [checkoutOrigin, provider]);
  Object.assign(top, { defaultView: { origin: "null" } });
  await page.controller.openItemDetail(item.id);
  assert.equal(page.fillButton(), null);
  assert.equal(page.fills().length, 0);
});

test("unknown, opaque and ambiguous recipient origins are never offered or sent values", async (t) => {
  const docs = Array.from({ length: 5 }, () => new MockDocument());
  for (const doc of docs) {
    input(doc, { autocomplete: "cc-number" });
  }
  const page = await checkout(t, docs, item, [
    checkoutOrigin, "about:blank", "https://user@checkout.example", checkoutOrigin, provider,
  ]);
  Object.assign(docs[3]!, { defaultView: { origin: "null" } });
  Object.assign(docs[4]!, { defaultView: {} });
  await page.controller.openItemDetail(item.id);
  await page.clickFill();
  assert.deepEqual(page.fills().map((fill) => fill.frameId), [0]);
  assert.equal(page.controller.getState().notice?.message, "Filled 1 field");
});

for (const timing of ["before", "during"]) {
  for (const change of [
    "tab", "navigation", "top replacement", "frame replacement", "frame origin", "opaque frame",
    "ambiguous frame", "lock", "sign out", "lock and unlock",
  ]) {
    test("no delivery after " + change + " " + timing + " origin confirmation", async (t) => {
      const top = new MockDocument();
      const child = new MockDocument();
      const sibling = new MockDocument();
      const holder = input(top, { autocomplete: "cc-name" });
      const number = input(child, { autocomplete: "cc-number" });
      const code = input(sibling, { autocomplete: "cc-csc" });
      const page = await checkout(t, [top, child, sibling], item, [checkoutOrigin, provider, otherProvider]);
      if (timing === "during") {
        await page.clickFill();
      }
      const prompt = timing === "during" ? page.consent() : null;
      prompt?.choose(0);
      switch (change) {
        case "tab":
          page.tab.id++;
          break;
        case "navigation":
          page.tab.url += "?changed";
          page.frames[0]!.url = page.tab.url;
          break;
        case "top replacement":
          page.frames[0]!.documentId = "replacement";
          break;
        case "frame replacement":
          page.frames[1]!.documentId = "replacement";
          break;
        case "frame origin":
          page.frames[1]!.url = otherProvider + "/payment";
          break;
        case "opaque frame":
          Object.assign(child, { defaultView: { origin: "null" } });
          break;
        case "ambiguous frame":
          page.frames.push({ ...page.frames[1]!, url: otherProvider + "/payment" });
          break;
        case "lock":
          page.mock.setStatus({ ...status, status: "locked" });
          break;
        case "sign out":
          page.mock.setStatus({ ...status, status: "signedOut", email: null });
          break;
        case "lock and unlock":
          page.mock.setStatus({ ...status, status: "locked" });
          page.mock.setStatus(status);
          break;
      }
      if (prompt) {
        prompt.confirm.userClick();
        await setImmediate();
      } else {
        await page.clickFill();
      }
      assert.equal(page.fills().length, 0);
      assert.deepEqual([holder.value, number.value, code.value], ["", "", ""]);
      assert.equal(page.controller.getState().cardConsent, null);
      assert.notEqual(page.controller.getState().notice?.kind, "success");
      assert.equal(page.watchers.size, 0);
    });
  }
}

for (const change of ["lock", "sign out", "navigate back", "leave detail"]) {
  test("an interrupted origin prompt cannot resume after " + change, async (t) => {
    const child = new MockDocument();
    input(child, { autocomplete: "cc-number" });
    const page = await checkout(t, [new MockDocument(), child], item, [checkoutOrigin, provider]);
    await page.clickFill();
    const prompt = page.consent();
    prompt.choose(0);
    switch (change) {
      case "lock":
        await page.controller.lock();
        break;
      case "sign out":
        await page.controller.signOut();
        break;
      case "navigate back":
        page.navigate(11);
        break;
      case "leave detail":
        page.controller.closeItemDetail();
        break;
    }
    await setImmediate();
    assert.equal(page.controller.getState().cardConsent, null);
    assert.equal(page.controller.getState().busyAction, null);
    assert.equal(page.watchers.size, 0);
    prompt.confirm.userClick();
    await setImmediate();
    assert.equal(page.fills().length, 0);
  });
}
