import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import { SaveCaptureController } from "../src/content/saveCapture.ts";
import type {
  PendingCapture,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import { MockDocument, MockEvent, installDomGlobals } from "./content/domShim.ts";

function makeStatus(): VaultStatus {
  return {
    status: "unlocked",
    transport: "wasm",
    nativeAvailable: false,
    email: "alice@example.com",
    baseUrl: "https://vault.example.com",
    canUnlockWithBiometrics: false,
    lastSyncAt: null,
    version: "0.1.0",
  };
}

function makeSummary(id: string, reprompt: number | null): VaultItemSummary {
  return {
    id,
    name: "Example",
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt,
    subtitle: null,
    username: "alice@example.com",
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["uriHost"],
  };
}

function makeItem(id: string, password: string): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: "Example",
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: {
      username: "alice@example.com",
      password,
      totp: null,
      uris: [{ uri: "https://app.example.com", matchType: null }],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

type Reply = (req: RuntimeRequest) => unknown;

function sender(requests: RuntimeRequest[], reply: Reply) {
  return async <K extends RuntimeRequest["type"]>(
    request: Extract<RuntimeRequest, { type: K }>,
  ): Promise<RuntimeResponseFor<K>> => {
    const req = request as RuntimeRequest;
    requests.push(req);
    const answer = reply(req);
    if (answer === undefined) {
      throw new Error(`Unexpected request ${req.type}`);
    }
    return answer as RuntimeResponseFor<K>;
  };
}

function buildLoginForm(doc: MockDocument) {
  const form = doc.createElement("form");
  const userInput = doc.createElement("input");
  userInput.setAttribute("type", "email");
  const passInput = doc.createElement("input");
  passInput.setAttribute("type", "password");
  form.appendChild(userInput);
  form.appendChild(passInput);
  doc.body.appendChild(form);
  return {
    form,
    user: userInput as unknown as HTMLInputElement,
    pass: passInput as unknown as HTMLInputElement,
  };
}

const wait = (ms = 20) => new Promise((resolve) => setTimeout(resolve, ms));

test("reprompt items are never filled inline and page-load autofill skips them", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const { user, pass } = buildLoginForm(doc);
    const requests: RuntimeRequest[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, (req) => {
        switch (req.type) {
          case "vault:getSettings":
            return { ok: true, result: { ...DEFAULT_SETTINGS, autofillOnPageLoad: true } };
          case "vault:getStatus":
            return { ok: true, result: makeStatus() };
          case "vault:listItemsForUri":
            return { ok: true, result: { items: [makeSummary("locked-down", 1)] } };
          case "vault:getItem":
            return {
              ok: false,
              error: { code: "repromptRequired", message: "needs master password" },
            };
          case "vault:takeCapture":
            return { ok: true, result: { capture: null } };
          default:
            return undefined;
        }
      }),
    });

    await controller.start();
    await wait();
    assert.equal(
      requests.some((r) => r.type === "vault:getItem"),
      false,
    );
    assert.equal(user.value, "");

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal(
      requests.some((r) => r.type === "vault:getItem"),
      true,
    );
    assert.equal(user.value, "");
    assert.equal(pass.value, "");
    assert.ok(controller.getToastMessage()?.includes("master password"));
    controller.destroy();
  } finally {
    restore();
  }
});

test("only user-initiated fills are flagged to the background as activity", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const { pass } = buildLoginForm(doc);
    const requests: RuntimeRequest[] = [];
    const reply: Reply = (req) => {
      switch (req.type) {
        case "vault:getSettings":
          return { ok: true, result: { ...DEFAULT_SETTINGS, autofillOnPageLoad: true } };
        case "vault:getStatus":
          return { ok: true, result: makeStatus() };
        case "vault:listItemsForUri":
          return { ok: true, result: { items: [makeSummary("item-1", null)] } };
        case "vault:getItem":
          return { ok: true, result: { item: makeItem("item-1", "pw-1") } };
        case "vault:takeCapture":
          return { ok: true, result: { capture: null } };
        default:
          return undefined;
      }
    };
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, reply),
    });

    await controller.start();
    await wait();
    assert.equal(pass.value, "pw-1");
    const pageLoad = requests.filter((r) => r.type === "vault:getItem");
    assert.equal(pageLoad.length, 1);
    assert.equal(
      (pageLoad[0] as Extract<RuntimeRequest, { type: "vault:getItem" }>).userInitiated,
      undefined,
    );

    await controller.handlePushMessage({ type: "content:quickFill" });
    const all = requests.filter(
      (r): r is Extract<RuntimeRequest, { type: "vault:getItem" }> => r.type === "vault:getItem",
    );
    assert.equal(all.length, 2);
    assert.equal(all[1]?.userInitiated, true);
    controller.destroy();
  } finally {
    restore();
  }
});

test("save capture replaces a pending banner when a corrected password has the same length", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const { form, user, pass } = buildLoginForm(doc);
    const requests: RuntimeRequest[] = [];
    const capture = new SaveCaptureController(doc as unknown as Document, {
      sendRuntimeMessage: sender(requests, (req) => {
        switch (req.type) {
          case "vault:listItemsForUri":
            return { ok: true, result: { items: [] } };
          case "vault:createItem":
            return { ok: true, result: { item: makeItem("created", "right1") } };
          case "vault:stashCapture":
            return { ok: true, result: { stashed: true } };
          case "vault:discardCapture":
            return { ok: true, result: { discarded: true } };
          default:
            return undefined;
        }
      }),
      isEnabled: () => true,
    });
    capture.attach();

    user.value = "bob@example.com";
    pass.value = "wrong1";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
    await wait();
    assert.equal(capture.isBannerOpen(), true);

    pass.value = "right1";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
    await wait();

    const confirm = capture
      .getBannerShadowRoot()
      ?.querySelector('[data-action="confirm"]') as HTMLElement | null;
    assert.ok(confirm);
    confirm.click();
    await wait();

    const created = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:createItem" }> =>
        r.type === "vault:createItem",
    );
    assert.equal(created?.item.login?.password, "right1");
    capture.destroy();
  } finally {
    restore();
  }
});

test("save capture reads the new password on password-change forms", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const user = doc.createElement("input");
    user.setAttribute("type", "text");
    user.setAttribute("name", "username");
    const current = doc.createElement("input");
    current.setAttribute("type", "password");
    current.setAttribute("autocomplete", "current-password");
    const fresh = doc.createElement("input");
    fresh.setAttribute("type", "password");
    fresh.setAttribute("autocomplete", "new-password");
    form.appendChild(user);
    form.appendChild(current);
    form.appendChild(fresh);
    doc.body.appendChild(form);

    const requests: RuntimeRequest[] = [];
    const capture = new SaveCaptureController(doc as unknown as Document, {
      sendRuntimeMessage: sender(requests, (req) => {
        switch (req.type) {
          case "vault:listItemsForUri":
            return { ok: true, result: { items: [makeSummary("item-1", null)] } };
          case "vault:getItem":
            return { ok: true, result: { item: makeItem("item-1", "old-password") } };
          case "vault:updateItem":
            return { ok: true, result: { item: makeItem("item-1", "brand-new-password") } };
          case "vault:stashCapture":
            return { ok: true, result: { stashed: true } };
          case "vault:discardCapture":
            return { ok: true, result: { discarded: true } };
          default:
            return undefined;
        }
      }),
      isEnabled: () => true,
    });
    capture.attach();

    (user as unknown as HTMLInputElement).value = "alice@example.com";
    (current as unknown as HTMLInputElement).value = "old-password";
    (fresh as unknown as HTMLInputElement).value = "brand-new-password";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
    await wait();

    const confirm = capture
      .getBannerShadowRoot()
      ?.querySelector('[data-action="confirm"]') as HTMLElement | null;
    assert.ok(confirm);
    confirm.click();
    await wait();

    const updated = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:updateItem" }> =>
        r.type === "vault:updateItem",
    );
    assert.equal(updated?.item.login?.password, "brand-new-password");
    capture.destroy();
  } finally {
    restore();
  }
});

test("a capture made before navigation is offered again by the next document", async () => {
  const restore = installDomGlobals();
  try {
    let stash: PendingCapture | null = null;
    const requests: RuntimeRequest[] = [];
    const reply: Reply = (req) => {
      switch (req.type) {
        case "vault:stashCapture":
          stash = {
            origin: "https://app.example.com",
            title: req.capture.title,
            username: req.capture.username,
            password: req.capture.password,
          };
          return { ok: true, result: { stashed: true } };
        case "vault:takeCapture": {
          const taken = stash;
          stash = null;
          return { ok: true, result: { capture: taken } };
        }
        case "vault:discardCapture":
          stash = null;
          return { ok: true, result: { discarded: true } };
        case "vault:listItemsForUri":
          return { ok: true, result: { items: [] } };
        case "vault:createItem":
          return { ok: true, result: { item: makeItem("created", "nav-secret") } };
        default:
          return undefined;
      }
    };

    const firstDoc = new MockDocument();
    firstDoc.location.origin = "https://app.example.com";
    firstDoc.location.href = "https://app.example.com/login";
    const { form, user, pass } = buildLoginForm(firstDoc);
    const first = new SaveCaptureController(firstDoc as unknown as Document, {
      sendRuntimeMessage: sender(requests, (req) =>
        req.type === "vault:listItemsForUri" ? new Promise(() => {}) : reply(req),
      ),
      isEnabled: () => true,
    });
    first.attach();
    user.value = "bob@example.com";
    pass.value = "nav-secret";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));
    await wait();
    assert.ok(stash);
    first.destroy();

    const secondDoc = new MockDocument();
    secondDoc.location.origin = "https://app.example.com";
    secondDoc.location.href = "https://app.example.com/home";
    const second = new SaveCaptureController(secondDoc as unknown as Document, {
      sendRuntimeMessage: sender(requests, reply),
      isEnabled: () => true,
    });
    second.attach();
    await second.resumePendingCapture();
    await wait();
    assert.equal(second.isBannerOpen(), true);

    const confirm = second
      .getBannerShadowRoot()
      ?.querySelector('[data-action="confirm"]') as HTMLElement | null;
    assert.ok(confirm);
    confirm.click();
    await wait();
    const created = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:createItem" }> =>
        r.type === "vault:createItem",
    );
    assert.equal(created?.item.login?.password, "nav-secret");
    assert.equal(stash, null);
    second.destroy();

    const wrongOriginDoc = new MockDocument();
    wrongOriginDoc.location.origin = "https://other.example.com";
    wrongOriginDoc.location.href = "https://other.example.com/";
    stash = {
      origin: "https://app.example.com",
      title: "t",
      username: "u",
      password: "p",
    };
    const third = new SaveCaptureController(wrongOriginDoc as unknown as Document, {
      sendRuntimeMessage: sender(requests, reply),
      isEnabled: () => true,
    });
    third.attach();
    await third.resumePendingCapture();
    await wait();
    assert.equal(third.isBannerOpen(), false);
    third.destroy();
  } finally {
    restore();
  }
});
