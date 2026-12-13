import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { filterVaultItems } from "../src/popup/format.ts";
import { renderVaultView } from "../src/popup/views/vaultView.ts";
import { renderWatchtowerView } from "../src/popup/views/watchtowerView.ts";
import type { VaultItem, WatchtowerReport } from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockTextNode,
  installDomGlobals,
} from "./content/domShim.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

const SECRET = "sk-live-secret-999";
const HIDDEN_VALUE = "hidden-extra-value";

function isoDay(offsetDays: number): string {
  const day = new Date();
  day.setUTCDate(day.getUTCDate() + offsetDays);
  return day.toISOString().slice(0, 10);
}

function baseItem(overrides: Partial<VaultItem>): VaultItem {
  return {
    id: "item",
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name: "Item",
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: { username: null, password: null, totp: null, uris: [] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...overrides,
  };
}

function apiCredential(expiry: string | null): VaultItem {
  return baseItem({
    id: "api-1",
    name: "Stripe key",
    notes: "rotate quarterly",
    fields: [
      { name: "Real Coffee kind", fieldType: "text", value: "api-credential", linkedId: null },
      { name: "Expires", fieldType: "text", value: expiry ?? "", linkedId: null },
      { name: "Scope", fieldType: "text", value: "read-only", linkedId: null },
      { name: "Signing secret", fieldType: "hidden", value: HIDDEN_VALUE, linkedId: null },
    ],
    login: {
      username: "key-id-42",
      password: SECRET,
      totp: "JBSWY3DPEHPK3PXP",
      uris: [{ uri: "https://api.stripe.example/v1", matchType: null }],
    },
    isApiCredential: true,
    apiCredentialExpiry: expiry,
  });
}

const plainLogin = baseItem({
  id: "login-1",
  name: "Forum",
  login: { username: "alice", password: "pw", totp: null, uris: [] },
});

const unlocked = {
  status: "unlocked" as const,
  transport: "wasm" as const,
  nativeAvailable: false,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

function allElements(root: MockElement): MockElement[] {
  return [root, ...root.children.flatMap(allElements)];
}

function labels(root: MockElement): string[] {
  return allElements(root)
    .filter((node) => node.classList.contains("detail-label"))
    .map((node) => node.textContent);
}

function buttonTexts(root: MockElement): string[] {
  return allElements(root)
    .filter((node) => node.tagName === "BUTTON")
    .map((node) => node.getAttribute("aria-label") ?? node.textContent);
}

function withDom(run: () => Promise<void>): () => Promise<void> {
  return async () => {
    const restore = installDomGlobals();
    const doc = new MockDocument();
    (doc as unknown as { createTextNode: (data: string) => MockTextNode }).createTextNode = (
      data,
    ) => new MockTextNode(data);
    const g = globalThis as Record<string, unknown>;
    const prevDocument = g.document;
    g.document = doc;
    try {
      await run();
    } finally {
      g.document = prevDocument;
      restore();
    }
  };
}

test("Logins excludes an API credential and API Credentials lists only it", () => {
  const summaries = [makeSummary(apiCredential(null)), makeSummary(plainLogin)];
  assert.deepEqual(
    filterVaultItems(summaries, "login", null).map((s) => s.id),
    ["login-1"],
  );
  assert.deepEqual(
    filterVaultItems(summaries, "apiCredential", null).map((s) => s.id),
    ["api-1"],
  );
  assert.deepEqual(
    filterVaultItems(summaries, "all", null).map((s) => s.id),
    ["api-1", "login-1"],
  );
});

test(
  "the vault list labels an API credential and offers an API Credentials filter",
  withDom(async () => {
    const mock = createMockPopupEnv({
      status: unlocked,
      items: [apiCredential(null), plainLogin],
    });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.setActiveViewTab("vault");
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    const chipLabels = allElements(view)
      .filter((node) => node.classList.contains("chip"))
      .map((node) => node.textContent);
    assert.deepEqual(chipLabels, ["API Credential", "Login"]);
    assert.ok(buttonTexts(view).includes("API Credentials"));
  }),
);

test(
  "the detail shows credential rows in order, without marker, Expires duplicate, TOTP or Fill",
  withDom(async () => {
    const expiry = isoDay(5);
    const item = apiCredential(expiry);
    const mock = createMockPopupEnv({
      status: unlocked,
      items: [item],
      activeTab: { id: 1, url: "https://example.com", title: "Example" },
    });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.openItemDetail(item.id);
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    assert.deepEqual(labels(view), [
      "Credential",
      "Key ID",
      "Endpoint",
      "Expires",
      "Scope",
      "Signing secret",
      "Notes",
    ]);
    const text = view.textContent;
    assert.ok(text.includes("API Credential"));
    assert.ok(text.includes("Expires in 5 days"));
    assert.ok(text.includes(expiry));
    assert.ok(!text.includes("api-credential"));
    assert.ok(!text.includes("Verification Code"));
    assert.ok(!text.includes(SECRET));
    assert.ok(!text.includes(HIDDEN_VALUE));
    assert.ok(text.includes("read-only"));
    assert.ok(!buttonTexts(view).includes("Fill"));
    assert.ok(buttonTexts(view).includes("Reveal"));
    const open = allElements(view).find((node) => node.getAttribute("href") !== null);
    assert.equal(open?.getAttribute("href"), "https://api.stripe.example/v1");
    assert.equal(open?.getAttribute("aria-label"), "Open");
  }),
);

test(
  "the Credential row reveals the secret",
  withDom(async () => {
    const item = apiCredential(null);
    const mock = createMockPopupEnv({ status: unlocked, items: [item] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.openItemDetail(item.id);
    const masked = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    const reveal = allElements(masked).find(
      (node) => node.tagName === "BUTTON" && node.getAttribute("aria-label") === "Reveal",
    );
    reveal?.dispatchEvent(new MockEvent("click", { bubbles: true }));
    const revealed = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    assert.ok(revealed.textContent.includes(SECRET));
  }),
);

test(
  "an expired credential says Expired and a far-future expiry carries no note",
  withDom(async () => {
    const expired = apiCredential(isoDay(-3));
    const mock = createMockPopupEnv({ status: unlocked, items: [expired] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.openItemDetail(expired.id);
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    assert.ok(view.textContent.includes("Expired"));

    const far = apiCredential(isoDay(90));
    const mockFar = createMockPopupEnv({ status: unlocked, items: [far] });
    const farController = new PopupController(mockFar.env);
    await farController.initialize();
    await farController.openItemDetail(far.id);
    const farView = renderVaultView(
      farController.getState(),
      farController,
    ) as unknown as MockElement;
    assert.ok(farView.textContent.includes(isoDay(90)));
    assert.ok(!farView.textContent.includes("Expires in"));
  }),
);

test(
  "a plain login detail is unchanged by the credential rules",
  withDom(async () => {
    const mock = createMockPopupEnv({ status: unlocked, items: [plainLogin] });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.openItemDetail(plainLogin.id);
    const view = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    assert.deepEqual(labels(view), ["Username", "Password"]);
    assert.ok(!view.textContent.includes("API Credential"));
  }),
);

function reportWith(expiring: WatchtowerReport["expiringCredentials"]): WatchtowerReport {
  return {
    totalLogins: 0,
    weakPasswords: [],
    reusedPasswordGroups: [],
    missingTwoFactor: [],
    reusedItemCount: 0,
    expiringCredentials: expiring,
  };
}

test(
  "Watchtower lists expiring credentials and hides the section when empty",
  withDom(async () => {
    const withRows = createMockPopupEnv({
      status: unlocked,
      items: [apiCredential(isoDay(5))],
      watchtowerReport: reportWith([
        { itemId: "api-1", itemName: "Stripe key", username: "key-id-42", expiry: isoDay(5) },
        { itemId: "api-2", itemName: "Old key", username: null, expiry: isoDay(-2) },
      ]),
    });
    const controller = new PopupController(withRows.env);
    await controller.initialize();
    await controller.setActiveViewTab("watchtower");
    const view = renderWatchtowerView(controller.getState(), controller) as unknown as MockElement;
    const text = view.textContent;
    assert.ok(text.includes("Expiring API Credentials"));
    assert.ok(text.includes("Stripe key"));
    assert.ok(text.includes("Expires in 5 days"));
    assert.ok(text.includes("Old key"));
    assert.ok(text.includes("Expired"));

    const empty = createMockPopupEnv({
      status: unlocked,
      items: [],
      watchtowerReport: reportWith([]),
    });
    const emptyController = new PopupController(empty.env);
    await emptyController.initialize();
    await emptyController.setActiveViewTab("watchtower");
    const emptyView = renderWatchtowerView(
      emptyController.getState(),
      emptyController,
    ) as unknown as MockElement;
    assert.ok(!emptyView.textContent.includes("Expiring API Credentials"));
  }),
);
