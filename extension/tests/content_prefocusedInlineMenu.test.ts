import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockShadowRoot,
  installDomGlobals,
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

const ITEMS: VaultItemSummary[] = [
  makeSummary("work", "Work", true),
  makeSummary("plain", "Plain", false),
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

function reply(
  settings: Partial<typeof DEFAULT_SETTINGS> = {},
  status: Partial<VaultStatus> = {},
): Reply {
  return (req) => {
    switch (req.type) {
      case "vault:getSettings":
        return { ok: true, result: { ...DEFAULT_SETTINGS, ...settings } };
      case "vault:getStatus":
        return { ok: true, result: makeStatus(status) };
      case "vault:listItemsForUri":
        return { ok: true, result: { items: ITEMS } };
      default:
        return undefined;
    }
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

function menuTitles(roots: MockShadowRoot[]): string[] {
  const live = roots.filter(
    (root) => root.host.isConnected && root.host.getAttribute("data-real-coffee-ui") === "dropdown",
  );
  const root = live[live.length - 1];
  assert.ok(root, "no open dropdown");
  return root
    .querySelectorAll('[role="option"]')
    .map((row) => row.querySelector(".rc-title")?.textContent ?? row.textContent);
}

const wait = (ms = 20) => new Promise((resolve) => setTimeout(resolve, ms));

function field(doc: MockDocument, attrs: Record<string, string>): MockElement {
  const form = doc.createElement("form");
  const input = doc.createElement("input");
  for (const [name, value] of Object.entries(attrs)) {
    input.setAttribute(name, value);
  }
  form.appendChild(input);
  doc.body.appendChild(form);
  return input;
}

async function startWithFocus(
  attrs: Record<string, string>,
  replyFn: Reply,
): Promise<{
  controller: ContentController;
  requests: RuntimeRequest[];
  shadows: ReturnType<typeof captureShadowRoots>;
  restore: () => void;
}> {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  const doc = new MockDocument();
  const input = field(doc, attrs);
  doc.activeElement = input;
  const requests: RuntimeRequest[] = [];
  const controller = new ContentController({
    doc: doc as unknown as Document,
    sendRuntimeMessage: sender(requests, replyFn),
  });
  await controller.start();
  await wait();
  return { controller, requests, shadows, restore };
}

test("a username field already focused when start runs gets the menu", async () => {
  const ctx = await startWithFocus({ type: "email" }, reply());
  try {
    assert.equal(ctx.controller.isDropdownOpen(), true);
    assert.deepEqual(menuTitles(ctx.shadows.roots), ["Work", "Plain"]);
  } finally {
    ctx.controller.destroy();
    ctx.shadows.restore();
    ctx.restore();
  }
});

test("a TOTP field already focused when start runs gets the TOTP menu", async () => {
  const ctx = await startWithFocus({ type: "text", autocomplete: "one-time-code" }, reply());
  try {
    assert.equal(ctx.controller.isDropdownOpen(), true);
    assert.deepEqual(menuTitles(ctx.shadows.roots), ["Work"]);
  } finally {
    ctx.controller.destroy();
    ctx.shadows.restore();
    ctx.restore();
  }
});

test("a locked vault shows the locked menu on an already focused field", async () => {
  const ctx = await startWithFocus({ type: "email" }, reply({}, { status: "locked" }));
  try {
    assert.equal(ctx.controller.isDropdownOpen(), true);
    assert.equal(
      ctx.requests.some((r) => r.type === "vault:listItemsForUri"),
      false,
    );
  } finally {
    ctx.controller.destroy();
    ctx.shadows.restore();
    ctx.restore();
  }
});

test("an already focused search field gets no menu", async () => {
  const ctx = await startWithFocus({ type: "search", name: "q" }, reply());
  try {
    assert.equal(ctx.controller.isDropdownOpen(), false);
    assert.equal(
      ctx.requests.some((r) => r.type === "vault:getStatus"),
      false,
    );
  } finally {
    ctx.controller.destroy();
    ctx.shadows.restore();
    ctx.restore();
  }
});

test("with showInlineMenu off an already focused field gets no menu", async () => {
  const ctx = await startWithFocus({ type: "email" }, reply({ showInlineMenu: false }));
  try {
    assert.equal(ctx.controller.isDropdownOpen(), false);
    assert.equal(
      ctx.requests.some((r) => r.type === "vault:getStatus"),
      false,
    );
  } finally {
    ctx.controller.destroy();
    ctx.shadows.restore();
    ctx.restore();
  }
});

test("focus that moves away before the status reply leaves the menu closed", async () => {
  const restore = installDomGlobals();
  const shadows = captureShadowRoots();
  try {
    const doc = new MockDocument();
    const input = field(doc, { type: "email" });
    doc.activeElement = input;
    const requests: RuntimeRequest[] = [];
    const base = reply();
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: sender(requests, (req) => {
        if (req.type === "vault:getStatus") {
          doc.activeElement = doc.body;
        }
        return base(req);
      }),
    });
    await controller.start();
    await wait();
    assert.equal(controller.isDropdownOpen(), false);
    controller.destroy();
  } finally {
    shadows.restore();
    restore();
  }
});
