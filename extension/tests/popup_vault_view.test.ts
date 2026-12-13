import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import { renderVaultView } from "../src/popup/views/vaultView.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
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

function item(id: string, name: string, over: Partial<VaultItem> = {}): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name,
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: { username: `${id}@example.com`, password: "pw", totp: null, uris: [] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...over,
  };
}

const github = item("v-1", "GitHub", { favorite: true });
const bank = item("v-2", "Bank", { reprompt: 1, folderId: "folder-1" });
const note = item("v-3", "Wi-Fi", { cipherType: "secureNote", login: null, secureNote: { noteType: 0 } });

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setImmediate(resolve));
}

async function mount(items: VaultItem[], withFolders = true): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status: unlocked,
    items,
    folders: withFolders
      ? [{ id: "folder-1", name: "Finance", creationDate: null, revisionDate: null }]
      : [],
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await settle();
  await controller.setActiveViewTab("vault");
  await settle();
  return {
    root,
    controller,
    teardown: () => {
      unmount();
      g.document = prevDocument;
      restore();
    },
  };
}

function rows(root: MockElement): MockElement[] {
  return (root.querySelector("#vault-items-container")?.querySelectorAll(".item") ?? []);
}

function chips(root: MockElement): MockElement[] {
  return root.querySelectorAll(".chip-btn");
}

function click(node: MockElement): void {
  node.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

test("the toolbar has a search field with a leading search icon and a square + New icon button", async () => {
  const h = await mount([github]);
  try {
    const input = h.root.querySelector("#vault-search-input");
    assert.ok(input);
    const wrap = h.root.querySelector(".input-wrap");
    assert.ok(wrap);
    assert.ok(wrap.classList.contains("has-lead"));
    assert.equal(wrap.querySelectorAll(".icon-search.icon-lead").length, 1);
    const toggle = h.root.querySelector("button[aria-haspopup]");
    assert.ok(toggle);
    assert.equal(toggle.textContent, "");
    assert.equal(toggle.getAttribute("aria-label"), "+ New");
    assert.equal(toggle.getAttribute("title"), "+ New");
    assert.ok(toggle.classList.contains("btn"));
    assert.ok(toggle.classList.contains("btn-square"));
    assert.equal(toggle.querySelectorAll(".icon-plus").length, 1);
  } finally {
    h.teardown();
  }
});

test("the chips are exactly the type filters plus a folder chip, and selecting one filters as before", async () => {
  const h = await mount([github, bank, note]);
  try {
    assert.deepEqual(
      chips(h.root).map((c) => c.textContent),
      ["All", "Login", "Secure Note", "API Credentials"],
    );
    const folder = h.root.querySelector("#vault-folder-filter");
    assert.ok(folder);
    assert.equal(folder.tagName, "SELECT");
    assert.equal(h.root.querySelectorAll(".icon-down").length, 1);
    assert.ok(!h.root.textContent.includes("Favorites"));
    assert.equal(rows(h.root).length, 3);
    assert.equal(chips(h.root).filter((c) => c.classList.contains("is-active")).length, 1);

    click(chips(h.root)[2]!);
    await settle();
    assert.equal(h.controller.getState().typeFilter, "secureNote");
    assert.deepEqual(
      rows(h.root).map((r) => r.querySelector(".name")?.textContent),
      ["Wi-Fi"],
    );
    const fresh = renderVaultView(h.controller.getState(), h.controller) as unknown as MockElement;
    const active = chips(fresh).filter((c) => c.classList.contains("is-active"));
    assert.deepEqual(
      active.map((c) => c.textContent),
      ["Secure Note"],
    );

    click(chips(h.root)[1]!);
    await settle();
    assert.equal(rows(h.root).length, 2);
  } finally {
    h.teardown();
  }
});

test("the folder chip opens the existing folder choice and filters by it", async () => {
  const h = await mount([github, bank, note]);
  try {
    const folder = h.root.querySelector("#vault-folder-filter") as unknown as MockElement & {
      value: string;
    };
    assert.deepEqual(
      folder.querySelectorAll("option").map((o) => o.textContent),
      ["All Folders", "Finance"],
    );
    folder.value = "folder-1";
    folder.dispatchEvent(new MockEvent("change", { bubbles: true }));
    await settle();
    assert.equal(h.controller.getState().folderFilter, "folder-1");
    assert.deepEqual(
      rows(h.root).map((r) => r.querySelector(".name")?.textContent),
      ["Bank"],
    );
  } finally {
    h.teardown();
  }
});

test("without folders there is no folder chip", async () => {
  const h = await mount([github], false);
  try {
    assert.equal(h.root.querySelector("#vault-folder-filter"), null);
  } finally {
    h.teardown();
  }
});

test("rows are compact list items in one card with avatar, name, subtitle, lock and chevron", async () => {
  const h = await mount([github, bank, note]);
  try {
    const card = h.root.querySelector("#vault-items-container");
    assert.ok(card);
    assert.ok(card.classList.contains("card"));
    assert.ok(card.classList.contains("list"));
    const list = rows(h.root);
    assert.equal(list.length, 3);
    for (const row of list) {
      assert.equal(row.tagName, "BUTTON");
      assert.ok(row.classList.contains("compact"));
      assert.equal(row.querySelectorAll(".avatar").length, 1);
      assert.equal(row.querySelectorAll(".icon-chev").length, 1);
    }
    const byName = (name: string) =>
      list.find((r) => r.querySelector(".name")?.textContent.includes(name))!;
    assert.equal(byName("GitHub").querySelector(".avatar")?.textContent, "G");
    assert.equal(byName("GitHub").querySelector(".name")?.textContent, "★ GitHub");
    assert.equal(byName("GitHub").querySelector(".user")?.textContent, "v-1@example.com");
    assert.equal(byName("GitHub").querySelectorAll(".icon-lock").length, 0);
    assert.equal(byName("Bank").querySelectorAll(".icon-lock").length, 1);
    assert.equal(byName("Wi-Fi").querySelector(".user")?.textContent, "");
  } finally {
    h.teardown();
  }
});

test("clicking a row opens the item detail", async () => {
  const h = await mount([github]);
  try {
    click(rows(h.root)[0]!);
    await settle();
    assert.equal(h.controller.getState().selectedItem?.id, "v-1");
  } finally {
    h.teardown();
  }
});

test("the empty state is a card with centred muted text and keeps its wording", async () => {
  const h = await mount([github]);
  try {
    const input = h.root.querySelector("#vault-search-input") as unknown as MockElement & {
      value: string;
    };
    input.value = "zzz-no-match";
    input.dispatchEvent(new MockEvent("input", { bubbles: true }));
    await settle();
    const container = h.root.querySelector("#vault-items-container");
    assert.ok(container);
    assert.ok(container.classList.contains("card"));
    const empty = container.querySelector(".empty");
    assert.ok(empty);
    assert.equal(empty.textContent, "No items match your search.");
    assert.equal(rows(h.root).length, 0);
  } finally {
    h.teardown();
  }
});
