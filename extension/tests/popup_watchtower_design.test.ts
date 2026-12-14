import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { renderWatchtowerView } from "../src/popup/views/watchtowerView.ts";
import type { VaultItem, VaultStatus, WatchtowerReport } from "../src/shared/types.ts";
import { MockDocument, MockElement, MockEvent, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const unlocked: VaultStatus = {
  status: "unlocked",
  transport: "wasm",
  nativeAvailable: false,
  email: "alice@example.com",
  baseUrl: "https://vault.example",
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

const weakItem: VaultItem = {
  id: "weak-1",
  organizationId: null,
  folderId: null,
  cipherType: "login",
  name: "Old Forum",
  notes: null,
  favorite: false,
  reprompt: null,
  fields: [],
  login: { username: "alice", password: "password123", totp: null, uris: [] },
  secureNote: null,
  card: null,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

const report: WatchtowerReport = {
  totalLogins: 4,
  weakPasswords: [
    {
      itemId: "weak-1",
      itemName: "Old Forum",
      username: "alice",
      assessment: { strength: "veryWeak", score: 0, reasons: ["tooShort"], isWeak: true },
    },
  ],
  reusedPasswordGroups: [
    {
      items: [
        { itemId: "re-1", itemName: "Shop", username: null },
        { itemId: "re-2", itemName: "Blog", username: "bob" },
      ],
    },
  ],
  missingTwoFactor: [{ itemId: "mf-1", itemName: "Mail", username: "carol" }],
  reusedItemCount: 2,
  expiringCredentials: [
    { itemId: "ex-1", itemName: "Stripe key", username: "key-1", expiry: "2099-01-01" },
  ],
};

async function render(
  status: VaultStatus,
  config: { watchtowerReport?: WatchtowerReport; watchtowerUnsupported?: boolean },
  check: (view: MockElement, controller: PopupController) => void | Promise<void>,
): Promise<void> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  g.document = new MockDocument();
  try {
    const mock = createMockPopupEnv({ status, items: [weakItem], ...config });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.setActiveViewTab("watchtower");
    const view = renderWatchtowerView(controller.getState(), controller) as unknown as MockElement;
    await check(view, controller);
  } finally {
    g.document = prevDocument;
    restore();
  }
}

function click(node: MockElement): void {
  node.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

test("watchtower summary renders as a card of rows", async () => {
  await render(unlocked, { watchtowerReport: report }, (view) => {
    const first = view.querySelectorAll(".card")[0];
    assert.ok(first);
    assert.equal(first.querySelectorAll(".set-row").length, 4);
    const text = first.textContent;
    for (const label of ["Total Logins", "Weak Passwords", "Reused Passwords", "Missing 2FA"]) {
      assert.ok(text.includes(label), label);
    }
    assert.equal(view.querySelectorAll(".wt-card").length, 0);
  });
});

test("watchtower findings are rows in cards under section captions", async () => {
  await render(unlocked, { watchtowerReport: report }, (view) => {
    const caps = view.querySelectorAll(".cap").map((n) => n.textContent);
    assert.deepEqual(caps, [
      "Weak Passwords",
      "Reused Passwords",
      "Missing 2FA",
      "Expiring API Credentials",
    ]);
    const finding = view.querySelectorAll(".item");
    assert.equal(finding.length, 5);
    for (const row of finding) {
      assert.ok(row.parentElement?.className.split(" ").includes("card"));
      assert.ok(row.querySelector(".chip"));
    }
  });
});

test("clicking a finding row opens its item", async () => {
  await render(unlocked, { watchtowerReport: report }, async (view, controller) => {
    const rows = view.querySelectorAll(".item");
    click(rows[0]!);
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(controller.getState().activeViewTab, "vault");
    assert.equal(controller.getState().selectedItem?.id, "weak-1");
  });
});

test("analyze, refresh and the bridge notice use the system controls", async () => {
  await render(unlocked, {}, (_view, controller) => {
    const idle = renderWatchtowerView(
      { ...controller.getState(), watchtowerReport: null, watchtowerLoading: false },
      controller,
    ) as unknown as MockElement;
    const button = idle.querySelector(".btn-primary");
    assert.equal(button?.textContent, "Analyze Vault");
    const loading = renderWatchtowerView(
      { ...controller.getState(), watchtowerLoading: true },
      controller,
    ) as unknown as MockElement;
    assert.ok(loading.querySelector(".notice-info"));
  });
  await render(unlocked, { watchtowerReport: report }, (view) => {
    const refresh = view.querySelector(".section-header")?.querySelector("button");
    assert.equal(refresh?.textContent, "Refresh");
  });
  await render(unlocked, { watchtowerUnsupported: true }, (view) => {
    assert.ok(view.querySelector(".notice.notice-info"));
    assert.equal(view.querySelector(".info-box"), null);
    assert.equal(view.querySelector(".btn")?.textContent, "Open Settings");
  });
});
