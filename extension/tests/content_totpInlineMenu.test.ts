import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockShadowRoot,
  installDomGlobals,
  userClick,
} from "./content/domShim.ts";

function makeStatus(overrides: Partial<VaultStatus> = {}): VaultStatus {
  return {
    status: "unlocked",
    transport: "native",
    nativeAvailable: true,
    email: "alice@example.com",
    baseUrl: "https://vault.example.com",
    canUnlockWithBiometrics: true,
    lastSyncAt: null,
    version: "0.1.0",
    ...overrides,
  };
}

function makeSummary(id: string, name: string, hasTotp: boolean): VaultItemSummary {
  return {
    id,
    name,
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username: `${id}@example.com`,
    subtitle: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp,
    score: 100,
    domainMatched: true,
    matchedFields: ["uriHost"],
  };
}

function makeItem(id: string): VaultItem {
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
      username: `${id}@example.com`,
      password: "pw-secret",
      totp: "JBSWY3DPEHPK3PXP",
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

const ITEMS: VaultItemSummary[] = [
  makeSummary("work", "Work", true),
  makeSummary("plain", "Plain", false),
  makeSummary("home", "Home", true),
];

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

function captureShadowRoots(): { roots: MockShadowRoot[]; restore: () => void } {
  const roots: MockShadowRoot[] = [];
  const original = MockElement.prototype.attachShadow;
  MockElement.prototype.attachShadow = function (this: MockElement, init) {
    const root = original.call(this, init);
    roots.push(root);
    return root;
  };
  return {
    roots,
    restore: () => {
      MockElement.prototype.attachShadow = original;
    },
  };
}

function menuRows(roots: MockShadowRoot[]): MockElement[] {
  const live = roots.filter(
    (root) => root.host.isConnected && root.host.getAttribute("data-real-coffee-ui") === "dropdown",
  );
  const root = live[live.length - 1];
  assert.ok(root, "no open dropdown");
  return root.querySelectorAll('[role="option"]');
}

function buildTotpStepPage(doc: MockDocument) {
  const newsletter = doc.createElement("form");
  const email = doc.createElement("input");
  email.setAttribute("type", "email");
  newsletter.appendChild(email);
  doc.body.appendChild(newsletter);

  const form = doc.createElement("form");
  const code = doc.createElement("input");
  code.setAttribute("type", "text");
  code.setAttribute("autocomplete", "one-time-code");
  form.appendChild(code);
  doc.body.appendChild(form);
  return { email, code };
}

function buildPasswordPage(doc: MockDocument) {
  const form = doc.createElement("form");
  const pass = doc.createElement("input");
  pass.setAttribute("type", "password");
  form.appendChild(pass);
  doc.body.appendChild(form);
  return { pass };
}

const wait = (ms = 20) => new Promise((resolve) => setTimeout(resolve, ms));

function unlockedReply(extra: Reply = () => undefined): Reply {
  return (req) => {
    switch (req.type) {
      case "vault:getSettings":
        return { ok: true, result: DEFAULT_SETTINGS };
      case "vault:getStatus":
        return { ok: true, result: makeStatus() };
      case "vault:listItemsForUri":
        return { ok: true, result: { items: ITEMS } };
      case "vault:getItem":
        return { ok: true, result: { item: makeItem(req.id) } };
      case "vault:generateTotp":
        return {
          ok: true,
          result: { code: `code-${req.itemId}`, periodSeconds: 30, remainingSeconds: 20 },
        };
      default:
        return extra(req);
    }
  };
}

function rowNames(rows: MockElement[]): string[] {
  return rows.map((row) => row.querySelector(".rc-title")?.textContent ?? "");
}

test("focusing the TOTP field of a totpStep form lists only this page's items with a TOTP", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const { code } = buildTotpStepPage(doc);
    const requests: RuntimeRequest[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, unlockedReply()),
    });

    await controller.start();
    code.focus();
    await wait();

    assert.equal(controller.isDropdownOpen(), true);
    assert.deepEqual(rowNames(menuRows(shadows.roots)), ["Work", "Home"]);
    const list = requests.find((r) => r.type === "vault:listItemsForUri");
    assert.equal(
      (list as Extract<RuntimeRequest, { type: "vault:listItemsForUri" }>).uri,
      "https://app.example.com/login",
    );
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

test("choosing an item from a TOTP-anchored menu fills only the code from vault:generateTotp", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const { email, code } = buildTotpStepPage(doc);
    const requests: RuntimeRequest[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, unlockedReply()),
    });
    const events: string[] = [];
    for (const type of ["input", "change", "blur"]) {
      code.addEventListener(type, () => {
        events.push(type);
      });
    }

    await controller.start();
    code.focus();
    await wait();
    userClick(menuRows(shadows.roots)[1]);
    await wait();

    const codeInput = code as unknown as HTMLInputElement;
    assert.equal(codeInput.value, "code-home");
    assert.deepEqual(events, ["input", "change", "blur"]);
    assert.equal((email as unknown as HTMLInputElement).value, "");
    const totpRequests = requests.filter(
      (r): r is Extract<RuntimeRequest, { type: "vault:generateTotp" }> =>
        r.type === "vault:generateTotp",
    );
    assert.deepEqual(
      totpRequests.map((r) => r.itemId),
      ["home"],
    );
    assert.equal(
      requests.some((r) => r.type === "clipboard:copy"),
      false,
    );
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

test("a reprompt item chosen from a TOTP-anchored menu gets the same reprompt as a username fill", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const { code } = buildTotpStepPage(doc);
    const requests: RuntimeRequest[] = [];
    const reprompting: Reply = (req) =>
      req.type === "vault:getItem"
        ? { ok: false, error: { code: "repromptRequired", message: "needs master password" } }
        : unlockedReply()(req);
    const repromptController = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, reprompting),
    });

    await repromptController.start();
    code.focus();
    await wait();
    userClick(menuRows(shadows.roots)[0]);
    await wait();

    assert.equal((code as unknown as HTMLInputElement).value, "");
    assert.equal(
      requests.some((r) => r.type === "vault:generateTotp"),
      false,
    );
    const getItem = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:getItem" }> => r.type === "vault:getItem",
    );
    assert.equal(getItem?.userInitiated, true);
    assert.equal(
      repromptController.getToastMessage(),
      "This item needs your master password. Fill it from the Real Coffee toolbar popup",
    );
    repromptController.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

async function lockedMenuText(
  status: VaultStatus,
  build: (doc: MockDocument) => MockElement,
): Promise<{ open: boolean; rows: string[] }> {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const target = build(doc);
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender([], (req) => {
        switch (req.type) {
          case "vault:getSettings":
            return { ok: true, result: DEFAULT_SETTINGS };
          case "vault:getStatus":
            return { ok: true, result: status };
          default:
            return undefined;
        }
      }),
    });
    await controller.start();
    target.focus();
    await wait();
    const open = controller.isDropdownOpen();
    const rows = open ? menuRows(shadows.roots).map((row) => row.textContent) : [];
    controller.destroy();
    return { open, rows };
  } finally {
    shadows.restore();
    restore();
  }
}

test("with the vault locked or signed out the TOTP field shows the same state as the password field", async () => {
  const states = [
    makeStatus({ status: "locked" }),
    makeStatus({
      status: "locked",
      transport: "wasm",
      nativeAvailable: false,
      canUnlockWithBiometrics: false,
    }),
    makeStatus({ status: "signedOut" }),
  ];
  for (const status of states) {
    const totp = await lockedMenuText(status, (doc) => buildTotpStepPage(doc).code);
    const password = await lockedMenuText(status, (doc) => buildPasswordPage(doc).pass);
    assert.equal(password.open, true);
    assert.deepEqual(totp, password);
  }
});

test("unlocking from a TOTP-anchored menu refreshes the list with the TOTP filter kept", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const { code } = buildTotpStepPage(doc);
    let locked = true;
    const requests: RuntimeRequest[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, (req) => {
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus({ status: locked ? "locked" : "unlocked" }) };
        }
        if (req.type === "vault:unlockWithBiometrics") {
          locked = false;
          return { ok: true, result: makeStatus() };
        }
        return unlockedReply()(req);
      }),
    });

    await controller.start();
    code.focus();
    await wait();
    const lockedRows = menuRows(shadows.roots);
    assert.equal(lockedRows.length, 1);
    userClick(lockedRows[0]);
    await wait();

    assert.ok(requests.some((r) => r.type === "vault:unlockWithBiometrics"));
    assert.equal(controller.isDropdownOpen(), true);
    assert.deepEqual(rowNames(menuRows(shadows.roots)), ["Work", "Home"]);
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

test("choosing an item from the TOTP field of a login form fills only the code", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const user = doc.createElement("input");
    user.setAttribute("type", "email");
    const pass = doc.createElement("input");
    pass.setAttribute("type", "password");
    const code = doc.createElement("input");
    code.setAttribute("type", "text");
    code.setAttribute("autocomplete", "one-time-code");
    form.appendChild(user);
    form.appendChild(pass);
    form.appendChild(code);
    doc.body.appendChild(form);
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender([], unlockedReply()),
    });

    await controller.start();
    code.focus();
    await wait();
    assert.deepEqual(rowNames(menuRows(shadows.roots)), ["Work", "Home"]);
    userClick(menuRows(shadows.roots)[0]);
    await wait();

    assert.equal((code as unknown as HTMLInputElement).value, "code-work");
    assert.equal((user as unknown as HTMLInputElement).value, "");
    assert.equal((pass as unknown as HTMLInputElement).value, "");
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

test("the quick-fill picker anchored on a TOTP field keeps the TOTP filter", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const { code } = buildTotpStepPage(doc);
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender([], unlockedReply()),
    });

    code.focus();
    await controller.handlePushMessage({ type: "content:quickFill" });

    assert.deepEqual(rowNames(menuRows(shadows.roots)), ["Work", "Home"]);
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});

test("focusing the GitHub two-factor field opens the TOTP-filtered menu", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const code = doc.createElement("input");
    code.setAttribute("type", "text");
    code.setAttribute("name", "app_otp");
    code.setAttribute("id", "app_totp");
    code.setAttribute("autocomplete", "off");
    code.setAttribute("inputmode", "numeric");
    code.setAttribute("placeholder", "XXXXXX");
    form.appendChild(code);
    doc.body.appendChild(form);
    const requests: RuntimeRequest[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, unlockedReply()),
    });

    await controller.start();
    code.focus();
    await wait();

    assert.equal(controller.isDropdownOpen(), true);
    assert.deepEqual(rowNames(menuRows(shadows.roots)), ["Work", "Home"]);
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});
