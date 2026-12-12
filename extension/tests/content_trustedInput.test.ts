import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import { InlineDropdown } from "../src/content/inlineDropdown.ts";
import { PasskeyPrompt } from "../src/content/passkeyPrompt.ts";
import { ShadowToast } from "../src/content/shadowUi.ts";
import { WebAuthnBridge } from "../src/content/webauthnBridge.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type PasskeySummary,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import {
  WEBAUTHN_BRIDGE_CHANNEL,
  serializeCreateOptions,
  serializeGetOptions,
  validatedRpIdForOrigin,
  type SerializedPasskeyCreateOptions,
  type SerializedPasskeyGetOptions,
} from "../src/shared/webauthn.ts";
import {
  MockDocument,
  MockKeyboardEvent,
  installDomGlobals,
  userClick,
} from "./content/domShim.ts";

const IMPORTANT_PROPS = [
  "position",
  "z-index",
  "opacity",
  "visibility",
  "display",
  "pointer-events",
  "transform",
];

function assertShielded(host: HTMLElement | null): void {
  assert.ok(host);
  for (const prop of IMPORTANT_PROPS) {
    const style = host.style as unknown as {
      getPropertyPriority(name: string): string;
      getPropertyValue(name: string): string;
    };
    assert.equal(style.getPropertyPriority(prop), "important", `${prop} must be important`);
    assert.notEqual(style.getPropertyValue(prop), "", `${prop} must be set`);
  }
}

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

function makeSummary(id: string, name: string): VaultItemSummary {
  return {
    id,
    name,
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username: "alice@example.com",
    subtitle: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp: false,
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
      username: "alice@example.com",
      password: "pw-1",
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

function makePasskey(): PasskeySummary {
  return {
    itemId: "pk-item",
    itemName: "Example Corp",
    username: "alice@example.com",
    credentialId: "cred-1",
    vaultCredentialId: "vault-cred-1",
    rpId: "example.com",
    rpName: "Example",
    userName: "alice@example.com",
    userDisplayName: "Alice",
    creationDate: "2026-05-01T00:00:00Z",
    discoverable: true,
    credentialIndex: 0,
  };
}

function key(
  type: string,
  keyName: string,
  isTrusted: boolean,
  target?: unknown,
): MockKeyboardEvent {
  const event = new MockKeyboardEvent(type, {
    key: keyName,
    isTrusted,
    bubbles: true,
    cancelable: true,
  });
  if (target !== undefined) {
    event.target = target;
  }
  return event;
}

async function tick(ms = 10): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, ms));
}

test("zero-click fill: synthetic Enter on document does not fill, trusted Enter on the anchor does", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "email");
    const passInput = doc.createElement("input");
    passInput.setAttribute("type", "password");
    form.appendChild(userInput);
    form.appendChild(passInput);
    doc.body.appendChild(form);

    const requests: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        requests.push(req.type);
        if (req.type === "vault:getSettings") {
          return {
            ok: true,
            result: { ...DEFAULT_SETTINGS, autofillOnPageLoad: false, showInlineMenu: true },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: { items: [makeSummary("item-1", "Example")] },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getItem") {
          return {
            ok: true,
            result: { item: makeItem("item-1") },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:generateTotp" || req.type === "clipboard:copy") {
          return { ok: false, error: { code: "internal", message: "n/a" } } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.start();
    (passInput as unknown as { focus(): void }).focus();
    await tick();
    assert.equal(controller.isDropdownOpen(), true);

    passInput.dispatchEvent(key("keydown", "Enter", false, undefined) as never);
    doc.dispatchEvent(key("keydown", "Enter", false) as never);
    await tick();
    assert.equal(requests.includes("vault:getItem"), false);
    assert.equal((passInput as unknown as HTMLInputElement).value, "");
    assert.equal(controller.isDropdownOpen(), true);

    passInput.dispatchEvent(key("keydown", "Enter", true) as never);
    await tick();
    assert.equal(requests.includes("vault:getItem"), true);
    assert.equal((passInput as unknown as HTMLInputElement).value, "pw-1");
    controller.destroy();
  } finally {
    restore();
  }
});

test("InlineDropdown ignores untrusted keyboard and click events and does not move selection", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input");
    const other = doc.createElement("input");
    doc.body.appendChild(input);
    doc.body.appendChild(other);
    const selected: string[] = [];
    const dropdown = new InlineDropdown(doc as unknown as Document, {
      onSelectItem: (item) => {
        selected.push(item.id);
      },
      onUnlockBiometrics: () => {},
      onLockedAction: () => {},
    });
    dropdown.openForItems(input as unknown as HTMLInputElement, [
      makeSummary("a", "A"),
      makeSummary("b", "B"),
    ]);

    const ev = (name: string, trusted: boolean, target: unknown): KeyboardEvent =>
      key("keydown", name, trusted, target) as unknown as KeyboardEvent;

    assert.equal(dropdown.handleKeyDown(ev("ArrowDown", false, input)), false);
    assert.equal(dropdown.getActiveIndex(), 0);
    assert.equal(dropdown.handleKeyDown(ev("Enter", false, input)), false);
    assert.equal(dropdown.handleKeyDown(ev("Escape", false, input)), false);
    assert.equal(dropdown.isOpen(), true);
    assert.deepEqual(selected, []);

    assert.equal(dropdown.handleKeyDown(ev("ArrowDown", true, other)), false);
    assert.equal(dropdown.handleKeyDown(ev("Enter", true, other)), false);
    assert.equal(dropdown.handleKeyDown(ev("Enter", true, undefined)), false);
    assert.equal(dropdown.getActiveIndex(), 0);
    assert.deepEqual(selected, []);

    const rows = dropdown.getShadowRoot()?.querySelectorAll('[role="option"]');
    assert.ok(rows);
    (rows[1] as unknown as HTMLElement).click();
    assert.deepEqual(selected, []);
    assert.equal(dropdown.isOpen(), true);

    assert.equal(dropdown.handleKeyDown(ev("ArrowDown", true, input)), true);
    assert.equal(dropdown.getActiveIndex(), 1);
    assert.equal(dropdown.handleKeyDown(ev("Enter", true, input)), true);
    assert.deepEqual(selected, ["b"]);
    dropdown.destroy();
  } finally {
    restore();
  }
});

test("InlineDropdown ignores trusted events while its host is hidden by page styles", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input");
    doc.body.appendChild(input);
    const selected: string[] = [];
    const dropdown = new InlineDropdown(doc as unknown as Document, {
      onSelectItem: (item) => {
        selected.push(item.id);
      },
      onUnlockBiometrics: () => {},
      onLockedAction: () => {},
    });
    dropdown.openForItems(input as unknown as HTMLInputElement, [makeSummary("a", "A")]);
    const host = dropdown.getHostElement();
    assert.ok(host);
    host.style.opacity = "0";
    assert.equal(
      dropdown.handleKeyDown(key("keydown", "Enter", true, input) as unknown as KeyboardEvent),
      false,
    );
    const row = dropdown.getShadowRoot()?.querySelector('[role="option"]');
    userClick(row);
    assert.deepEqual(selected, []);
    host.style.opacity = "1";
    userClick(row);
    assert.deepEqual(selected, ["a"]);
    dropdown.destroy();
  } finally {
    restore();
  }
});

test("shadow hosts set anti-overlay styles with important priority", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input");
    doc.body.appendChild(input);

    const dropdown = new InlineDropdown(doc as unknown as Document, {
      onSelectItem: () => {},
      onUnlockBiometrics: () => {},
      onLockedAction: () => {},
    });
    dropdown.openForItems(input as unknown as HTMLInputElement, [makeSummary("a", "A")]);
    assertShielded(dropdown.getHostElement());
    const dropdownStyle = dropdown.getHostElement()?.style as unknown as {
      getPropertyPriority(name: string): string;
    };
    assert.equal(dropdownStyle.getPropertyPriority("top"), "important");
    assert.equal(dropdownStyle.getPropertyPriority("left"), "important");
    dropdown.destroy();

    const toast = new ShadowToast(doc as unknown as Document);
    toast.show("hello");
    assertShielded(toast.getHostElement());
    toast.destroy();

    const prompt = new PasskeyPrompt(doc as unknown as Document);
    const pending = prompt.openLockedWasm({ mode: "get", rpId: "example.com" });
    assertShielded(prompt.getHostElement());
    prompt.cancel();
    assert.deepEqual(await pending, "fallback");
  } finally {
    restore();
  }
});

test("PasskeyPrompt accepts only trusted input after the 500 ms activation delay", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    let clock = 1_000;
    const prompt = new PasskeyPrompt(doc as unknown as Document, { now: () => clock });
    const passkey = makePasskey();
    const decision = prompt.openGetChooser({ rpId: "example.com", passkeys: [passkey] });
    let settled = false;
    void decision.then(() => {
      settled = true;
    });
    const shadow = prompt.getShadowRoot();
    assert.ok(shadow);
    const confirm = shadow.querySelector('[data-action="confirm"]');
    assert.ok(confirm);

    (confirm as unknown as HTMLElement).click();
    doc.dispatchEvent(key("keydown", "Enter", false) as never);
    await tick(5);
    assert.equal(settled, false);

    userClick(confirm);
    doc.dispatchEvent(key("keydown", "Enter", true) as never);
    clock += 499;
    userClick(confirm);
    doc.dispatchEvent(key("keydown", "Enter", true) as never);
    await tick(5);
    assert.equal(settled, false);

    clock += 1;
    doc.dispatchEvent(key("keydown", "Enter", false) as never);
    (confirm as unknown as HTMLElement).click();
    await tick(5);
    assert.equal(settled, false);

    doc.dispatchEvent(key("keydown", "Enter", true) as never);
    const result = await decision;
    assert.deepEqual(result, { action: "assert", passkey });
  } finally {
    restore();
  }
});

test("PasskeyPrompt create, unlock and retry prompts ignore untrusted clicks", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    let clock = 0;
    const prompt = new PasskeyPrompt(doc as unknown as Document, { now: () => clock });

    const create = prompt.openCreateConfirmation({
      rpId: "example.com",
      rpName: "Example",
      userName: "bob",
      userDisplayName: null,
      existingLogins: [],
    });
    let createSettled = false;
    void create.then(() => {
      createSettled = true;
    });
    clock = 10_000;
    const save = prompt.getShadowRoot()?.querySelector('[data-action="confirm"]');
    assert.ok(save);
    (save as unknown as HTMLElement).click();
    doc.dispatchEvent(key("keydown", "Enter", false) as never);
    await tick(5);
    assert.equal(createSettled, false);
    userClick(save);
    assert.deepEqual(await create, { action: "create", targetItemId: null, itemName: "Example" });

    const unlock = prompt.openLockedBiometrics({ mode: "get", rpId: "example.com" });
    let unlockSettled = false;
    void unlock.then(() => {
      unlockSettled = true;
    });
    clock = 20_000;
    const touch = prompt.getShadowRoot()?.querySelector('[data-action="unlock-biometrics"]');
    assert.ok(touch);
    (touch as unknown as HTMLElement).click();
    await tick(5);
    assert.equal(unlockSettled, false);
    userClick(touch);
    assert.equal(await unlock, "unlock");

    const retry = prompt.openLockedWasm({ mode: "get", rpId: "example.com" });
    let retrySettled = false;
    void retry.then(() => {
      retrySettled = true;
    });
    clock = 30_000;
    const retryBtn = prompt.getShadowRoot()?.querySelector('[data-action="retry"]');
    assert.ok(retryBtn);
    (retryBtn as unknown as HTMLElement).click();
    await tick(5);
    assert.equal(retrySettled, false);
    userClick(retryBtn);
    assert.equal(await retry, "retry");
  } finally {
    restore();
  }
});

test("validatedRpIdForOrigin follows the rc-core registrable-suffix rule", () => {
  assert.equal(validatedRpIdForOrigin("app.example.com", "https://app.example.com"), "app.example.com");
  assert.equal(validatedRpIdForOrigin("example.com", "https://app.example.com"), "example.com");
  assert.equal(validatedRpIdForOrigin("EXAMPLE.com.", "https://app.example.com"), "example.com");
  assert.equal(validatedRpIdForOrigin("localhost", "http://localhost:3000"), "localhost");
  assert.equal(validatedRpIdForOrigin("evil.com", "https://app.example.com"), null);
  assert.equal(validatedRpIdForOrigin("example.com", "https://notexample.com"), null);
  assert.equal(validatedRpIdForOrigin("com", "https://app.example.com"), null);
  assert.equal(validatedRpIdForOrigin("co.uk", "https://shop.example.co.uk"), null);
  assert.equal(validatedRpIdForOrigin("example.co.uk", "https://shop.example.co.uk"), "example.co.uk");
  assert.equal(validatedRpIdForOrigin("github.io", "https://alice.github.io"), null);
  assert.equal(validatedRpIdForOrigin("localhost", "https://app.localhost"), null);
  assert.equal(validatedRpIdForOrigin("127.0.0.1", "https://127.0.0.1"), null);
  assert.equal(validatedRpIdForOrigin("127.0.0.1", "http://127.0.0.1:8080"), null);
  assert.equal(validatedRpIdForOrigin("0.1", "https://127.0.0.1"), null);
  assert.equal(validatedRpIdForOrigin("::1", "https://[::1]"), null);
  assert.equal(validatedRpIdForOrigin("example.com", "http://app.example.com"), null);
  assert.equal(validatedRpIdForOrigin("example.com/evil", "https://app.example.com"), null);
  assert.equal(validatedRpIdForOrigin("", "https://app.example.com"), null);
  assert.equal(validatedRpIdForOrigin("example.com", "null"), null);
});

test("serialized WebAuthn options carry the requested user verification level, not a verified flag", () => {
  const getOpts = (uv?: UserVerificationRequirement): SerializedPasskeyGetOptions =>
    serializeGetOptions(
      { challenge: new Uint8Array([1]), userVerification: uv } as PublicKeyCredentialRequestOptions,
      "example.com",
    );
  assert.equal(getOpts("required").userVerification, "required");
  assert.equal(getOpts("discouraged").userVerification, "discouraged");
  assert.equal(getOpts().userVerification, "preferred");
  assert.equal("userVerified" in getOpts(), false);

  const created: SerializedPasskeyCreateOptions = serializeCreateOptions(
    {
      rp: { id: "example.com", name: "Example" },
      user: { id: new Uint8Array([1]), name: "a", displayName: "A" },
      challenge: new Uint8Array([1]),
      pubKeyCredParams: [{ type: "public-key", alg: -7 }],
      authenticatorSelection: { userVerification: "required" },
    },
    "example.com",
  );
  assert.equal(created.userVerification, "required");
  assert.equal("userVerified" in created, false);
});

interface FakeWindow {
  location: { href: string; origin: string; hostname: string };
  top: FakeWindow;
  self: FakeWindow;
  addEventListener(type: string, fn: (event: { source: unknown; data: unknown }) => void): void;
  removeEventListener(type: string, fn: (event: { source: unknown; data: unknown }) => void): void;
  postMessage(data: unknown, targetOrigin?: string): void;
}

function makeWindow(origin: string, hostname: string): FakeWindow {
  const listeners = new Set<(event: { source: unknown; data: unknown }) => void>();
  const win: FakeWindow = {
    location: { href: `${origin}/login`, origin, hostname },
    top: undefined as unknown as FakeWindow,
    self: undefined as unknown as FakeWindow,
    addEventListener(type, fn) {
      if (type === "message") {
        listeners.add(fn);
      }
    },
    removeEventListener(type, fn) {
      if (type === "message") {
        listeners.delete(fn);
      }
    },
    postMessage(data) {
      const cloned = structuredClone(data);
      queueMicrotask(() => {
        for (const listener of [...listeners]) {
          listener({ source: win, data: cloned });
        }
      });
    },
  };
  win.top = win;
  win.self = win;
  return win;
}

interface BridgeHarness {
  win: FakeWindow;
  doc: MockDocument;
  prompt: PasskeyPrompt;
  requests: RuntimeRequest[];
  responses: Array<Record<string, unknown>>;
  send(kind: "get" | "create", options: unknown): Promise<Record<string, unknown>>;
  destroy(): void;
}

function makeBridge(
  win: FakeWindow,
  respond: (req: RuntimeRequest) => unknown,
): BridgeHarness {
  const doc = new MockDocument();
  doc.location.origin = win.location.origin;
  doc.location.href = win.location.href;
  doc.location.hostname = win.location.hostname;
  const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
  const requests: RuntimeRequest[] = [];
  const responses: Array<Record<string, unknown>> = [];
  const bridge = new WebAuthnBridge({
    win: win as unknown as Window,
    doc: doc as unknown as Document,
    prompt,
    sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> => {
      const req = request as RuntimeRequest;
      requests.push(req);
      return respond(req) as RuntimeResponseFor<K>;
    },
  });
  bridge.attach();
  let counter = 0;
  win.addEventListener("message", (event) => {
    const data = event.data as Record<string, unknown>;
    if (data.direction === "to-main" && data.kind === "response") {
      responses.push(data);
    }
  });
  return {
    win,
    doc,
    prompt,
    requests,
    responses,
    async send(kind, options) {
      counter += 1;
      const requestId = `req-${counter}`;
      win.postMessage({
        channel: WEBAUTHN_BRIDGE_CHANNEL,
        direction: "to-isolated",
        requestId,
        kind,
        options,
      });
      for (let i = 0; i < 200; i += 1) {
        const found = responses.find((r) => r.requestId === requestId);
        if (found) {
          return found;
        }
        await tick(5);
      }
      throw new Error("no response from bridge");
    },
    destroy() {
      bridge.destroy();
    },
  };
}

function getOptions(
  rpId: string,
  userVerification: UserVerificationRequirement = "preferred",
): SerializedPasskeyGetOptions {
  return { rpId, challenge: "Y2hhbGxlbmdl", allowCredentialIds: [], userVerification };
}

function createOptions(rpId: string): SerializedPasskeyCreateOptions {
  return {
    rpId,
    rpName: "Example",
    userHandle: "dXNlcg",
    userName: "bob",
    userDisplayName: null,
    challenge: "Y2hhbGxlbmdl",
    pubKeyCredParams: [-7],
    discoverable: true,
    userVerification: "preferred",
    excludeCredentialIds: ["ZXhjbHVkZWQ"],
    credPropsRequested: false,
  };
}

function unlockedVault(req: RuntimeRequest): unknown {
  if (req.type === "vault:getStatus") {
    return { ok: true, result: makeStatus() };
  }
  if (req.type === "vault:listPasskeysForRp") {
    return { ok: true, result: { passkeys: [makePasskey()] } };
  }
  return { ok: false, error: { code: "internal", message: "unexpected" } };
}

test("WebAuthn bridge falls back without any vault message when the RP ID does not belong to the origin", async () => {
  const restore = installDomGlobals();
  try {
    const cases: Array<{ origin: string; hostname: string; rpId: string; kind: "get" | "create" }> = [
      { origin: "https://app.example.com", hostname: "app.example.com", rpId: "evil.com", kind: "get" },
      { origin: "https://app.example.com", hostname: "app.example.com", rpId: "evil.com", kind: "create" },
      { origin: "https://app.example.com", hostname: "app.example.com", rpId: "com", kind: "get" },
      { origin: "https://shop.example.co.uk", hostname: "shop.example.co.uk", rpId: "co.uk", kind: "get" },
      { origin: "https://127.0.0.1", hostname: "127.0.0.1", rpId: "127.0.0.1", kind: "get" },
      { origin: "https://app.example.com", hostname: "app.example.com", rpId: "other.example.com", kind: "create" },
    ];
    for (const c of cases) {
      const harness = makeBridge(makeWindow(c.origin, c.hostname), unlockedVault);
      try {
        const res = await harness.send(
          c.kind,
          c.kind === "get" ? getOptions(c.rpId) : createOptions(c.rpId),
        );
        assert.equal(res.outcome, "fallback", `${c.origin} ${c.rpId} ${c.kind}`);
        assert.deepEqual(harness.requests, [], `${c.origin} ${c.rpId} must not contact the vault`);
        assert.equal(harness.prompt.getHostElement(), null);
      } finally {
        harness.destroy();
      }
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge accepts a registrable-domain suffix and http://localhost RP IDs", async () => {
  const restore = installDomGlobals();
  try {
    for (const c of [
      { origin: "https://app.example.com", hostname: "app.example.com", rpId: "example.com" },
      { origin: "http://localhost:3000", hostname: "localhost", rpId: "localhost" },
    ]) {
      const harness = makeBridge(makeWindow(c.origin, c.hostname), (req) => {
        if (req.type === "vault:listPasskeysForRp") {
          return { ok: true, result: { passkeys: [] } };
        }
        return unlockedVault(req);
      });
      try {
        const res = await harness.send("get", getOptions(c.rpId));
        assert.equal(res.outcome, "fallback");
        assert.deepEqual(
          harness.requests.map((r) => r.type),
          ["vault:getStatus", "vault:listPasskeysForRp"],
        );
      } finally {
        harness.destroy();
      }
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge falls back for cross-origin iframes without contacting the vault", async () => {
  const restore = installDomGlobals();
  try {
    const frame = makeWindow("https://app.example.com", "app.example.com");
    const top = makeWindow("https://embed.other.org", "embed.other.org");
    frame.top = top;
    const harness = makeBridge(frame, unlockedVault);
    try {
      const res = await harness.send("get", getOptions("example.com"));
      assert.equal(res.outcome, "fallback");
      const created = await harness.send("create", createOptions("example.com"));
      assert.equal(created.outcome, "fallback");
      assert.deepEqual(harness.requests, []);
      assert.equal(harness.prompt.getHostElement(), null);
    } finally {
      harness.destroy();
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge never answers InvalidStateError for an RP ID outside the origin", async () => {
  const restore = installDomGlobals();
  try {
    const harness = makeBridge(makeWindow("https://app.example.com", "app.example.com"), unlockedVault);
    try {
      const res = await harness.send("create", createOptions("evil.com"));
      assert.equal(res.outcome, "fallback");
      assert.equal(res.errorName, undefined);
      assert.deepEqual(harness.requests, []);
    } finally {
      harness.destroy();
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge offers exactly the logins the router lists as passkey targets", async () => {
  const restore = installDomGlobals();
  try {
    const guarded = { ...makeSummary("guarded-bob", "Guarded"), username: "bob", reprompt: 1 };
    const plainBob = { ...makeSummary("plain-bob", "Plain"), username: "bob" };
    const other = { ...makeSummary("other", "Other"), username: "carol" };
    for (const c of [
      { items: [other], offered: ["other", "__new__"], expectedTarget: null },
      {
        items: [guarded, plainBob],
        offered: ["guarded-bob", "plain-bob", "__new__"],
        expectedTarget: "guarded-bob",
      },
    ]) {
      const harness = makeBridge(makeWindow("https://app.example.com", "app.example.com"), (req) => {
        if (req.type === "vault:listPasskeysForRp") {
          return { ok: true, result: { passkeys: [] } };
        }
        if (req.type === "vault:listPasskeyTargets") {
          return { ok: true, result: { items: c.items } };
        }
        return unlockedVault(req);
      });
      try {
        const pending = harness.send("create", createOptions("example.com"));
        let offered: string[] = [];
        let selected: string | null = null;
        for (let i = 0; i < 200; i += 1) {
          const shadow = harness.prompt.getShadowRoot();
          const confirm = shadow?.querySelector('[data-action="confirm"]');
          if (shadow && confirm) {
            offered = Array.from(shadow.querySelectorAll("[data-target-id]")).map(
              (el) => el.getAttribute("data-target-id") ?? "",
            );
            selected = shadow.querySelector('[aria-checked="true"]')?.getAttribute("data-target-id") ?? null;
            userClick(confirm);
            break;
          }
          await tick(5);
        }
        await pending;
        assert.deepEqual(offered, c.offered);
        assert.equal(selected, c.expectedTarget ?? "__new__");
        const createReq = harness.requests.find((r) => r.type === "vault:createPasskey");
        assert.ok(createReq && createReq.type === "vault:createPasskey");
        assert.equal(createReq.request.targetItemId, c.expectedTarget);
      } finally {
        harness.destroy();
      }
    }
  } finally {
    restore();
  }
});

function standaloneStatus(overrides: Partial<VaultStatus> = {}): VaultStatus {
  return makeStatus({ transport: "wasm", nativeAvailable: false, canUnlockWithBiometrics: false, ...overrides });
}

function standaloneUnlockedVault(req: RuntimeRequest): unknown {
  if (req.type === "vault:getStatus") {
    return { ok: true, result: standaloneStatus() };
  }
  return unlockedVault(req);
}

async function clickThrough(harness: BridgeHarness, actions: string[]): Promise<void> {
  let step = 0;
  for (let i = 0; i < 200 && step < actions.length; i += 1) {
    const button = harness.prompt.getShadowRoot()?.querySelector(`[data-action="${actions[step]}"]`);
    if (button) {
      userClick(button);
      step += 1;
    }
    await tick(5);
  }
}

test("WebAuthn bridge in standalone mode reports userVerified false when the vault was already unlocked and falls back when UV is required", async () => {
  const restore = installDomGlobals();
  try {
    const required = makeBridge(makeWindow("https://app.example.com", "app.example.com"), standaloneUnlockedVault);
    try {
      const res = await required.send("get", getOptions("example.com", "required"));
      assert.equal(res.outcome, "fallback");
      assert.equal(required.requests.some((r) => r.type === "vault:listPasskeysForRp"), false);
      const created = await required.send("create", {
        ...createOptions("example.com"),
        userVerification: "required",
      });
      assert.equal(created.outcome, "fallback");
      assert.equal(required.requests.some((r) => r.type === "vault:createPasskey"), false);
    } finally {
      required.destroy();
    }

    const preferred = makeBridge(makeWindow("https://app.example.com", "app.example.com"), standaloneUnlockedVault);
    try {
      const pending = preferred.send("get", getOptions("example.com", "preferred"));
      for (let i = 0; i < 100; i += 1) {
        const confirm = preferred.prompt.getShadowRoot()?.querySelector('[data-action="confirm"]');
        if (confirm) {
          userClick(confirm);
          break;
        }
        await tick(5);
      }
      await pending;
      const assertReq = preferred.requests.find((r) => r.type === "vault:assertPasskey");
      assert.ok(assertReq && assertReq.type === "vault:assertPasskey");
      assert.equal(assertReq.request.userVerified, false);
    } finally {
      preferred.destroy();
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge in standalone mode reports userVerified true only after an unlock performed during the ceremony", async () => {
  const restore = installDomGlobals();
  try {
    let unlocked = false;
    const harness = makeBridge(makeWindow("https://app.example.com", "app.example.com"), (req) => {
      if (req.type === "vault:getStatus") {
        return { ok: true, result: standaloneStatus({ status: unlocked ? "unlocked" : "locked" }) };
      }
      return unlockedVault(req);
    });
    try {
      const pending = harness.send("get", getOptions("example.com", "required"));
      for (let i = 0; i < 200 && !harness.prompt.getShadowRoot()?.querySelector('[data-action="retry"]'); i += 1) {
        await tick(5);
      }
      unlocked = true;
      await clickThrough(harness, ["retry", "confirm"]);
      await pending;
      assert.equal(harness.requests.some((r) => r.type === "vault:unlockWithBiometrics"), false);
      const assertReq = harness.requests.find((r) => r.type === "vault:assertPasskey");
      assert.ok(assertReq && assertReq.type === "vault:assertPasskey");
      assert.equal(assertReq.request.userVerified, true);
    } finally {
      harness.destroy();
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge over the desktop bridge leaves user verification to the host after an unlock during the ceremony", async () => {
  const restore = installDomGlobals();
  try {
    let unlocked = false;
    const harness = makeBridge(makeWindow("https://app.example.com", "app.example.com"), (req) => {
      if (req.type === "vault:getStatus") {
        return { ok: true, result: makeStatus({ status: unlocked ? "unlocked" : "locked" }) };
      }
      if (req.type === "vault:unlockWithBiometrics") {
        unlocked = true;
        return { ok: true, result: makeStatus() };
      }
      return unlockedVault(req);
    });
    try {
      const pending = harness.send("get", getOptions("example.com", "required"));
      let step: "unlock" | "confirm" = "unlock";
      for (let i = 0; i < 200; i += 1) {
        const shadow = harness.prompt.getShadowRoot();
        const button = shadow?.querySelector(
          step === "unlock" ? '[data-action="unlock-biometrics"]' : '[data-action="confirm"]',
        );
        if (button) {
          userClick(button);
          if (step === "confirm") {
            break;
          }
          step = "confirm";
        }
        await tick(5);
      }
      await pending;
      const unlockReq = harness.requests.find((r) => r.type === "vault:unlockWithBiometrics");
      assert.ok(unlockReq && unlockReq.type === "vault:unlockWithBiometrics");
      assert.equal(
        unlockReq.reason,
        "Unlock Real Coffee to use a passkey for example.com",
      );
      const assertReq = harness.requests.find((r) => r.type === "vault:assertPasskey");
      assert.ok(assertReq && assertReq.type === "vault:assertPasskey");
      assert.equal("userVerified" in assertReq.request, false);
      assert.equal(assertReq.request.userVerification, "required");
    } finally {
      harness.destroy();
    }
  } finally {
    restore();
  }
});

test("WebAuthn bridge answers a malformed ceremony with a fallback and keeps serving later requests", async () => {
  const restore = installDomGlobals();
  try {
    const harness = makeBridge(makeWindow("https://app.example.com", "app.example.com"), (req) =>
      req.type === "vault:getStatus"
        ? { ok: true, result: makeStatus({ status: "signedOut" }) }
        : { ok: false, error: { code: "internal", message: "unexpected" } },
    );
    try {
      const broken = await harness.send("get", undefined);
      assert.equal(broken.outcome, "fallback");
      assert.equal(harness.requests.length, 0);

      const next = await harness.send("get", getOptions("example.com"));
      assert.equal(next.outcome, "fallback");
      assert.ok(harness.requests.some((r) => r.type === "vault:getStatus"));

      const another = await harness.send("create", createOptions("example.com"));
      assert.equal(another.outcome, "fallback");
    } finally {
      harness.destroy();
    }
  } finally {
    restore();
  }
});
