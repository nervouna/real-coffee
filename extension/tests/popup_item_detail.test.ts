import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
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
    login: { username: "octocat", password: "hunter2", totp: null, uris: [] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...over,
  };
}

const github = item("d-1", "GitHub", {
  folderId: "folder-1",
  notes: "Recovery codes are in the safe.",
  login: {
    username: "octocat",
    password: "hunter2",
    totp: "JBSWY3DPEHPK3PXP",
    uris: [{ uri: "https://github.com/login", matchType: null }],
  },
});

const credential = item("d-2", "Stripe", {
  isApiCredential: true,
  login: {
    username: "key-id-1",
    password: "sk_live_secret",
    totp: null,
    uris: [{ uri: "https://api.stripe.example/v1", matchType: null }],
  },
});

const note = item("d-3", "Wi-Fi", {
  cipherType: "secureNote",
  login: null,
  secureNote: { noteType: 0 },
  notes: "router password inside",
  fields: [{ name: "Pin", value: "4321", fieldType: "hidden", linkedId: null }] as VaultItem["fields"],
});

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
  await new Promise((resolve) => setImmediate(resolve));
}

async function open(target: VaultItem, url = "https://github.com/login"): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status: unlocked,
    items: [github, credential, note],
    activeTab: { id: 3, url, title: "tab" },
    folders: [{ id: "folder-1", name: "Personal", creationDate: null, revisionDate: null }],
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await settle();
  await controller.setActiveViewTab("vault");
  await settle();
  await controller.openItemDetail(target.id);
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

function click(node: MockElement): void {
  node.dispatchEvent(new MockEvent("click", { bubbles: true }));
}

function rowOf(root: MockElement, label: string): MockElement {
  const found = root
    .querySelectorAll(".drow")
    .find((row) => row.querySelector(".detail-label")?.textContent === label);
  assert.ok(found, `row ${label} not rendered`);
  return found;
}

function named(row: MockElement, label: string): MockElement | undefined {
  return row.querySelectorAll("button").find((b) => b.getAttribute("aria-label") === label);
}

test("the detail header has a named back icon button, an avatar, the name with its folder, and Edit", async () => {
  const h = await open(github);
  try {
    const head = h.root.querySelector(".dhead");
    assert.ok(head);
    const back = named(head, "Back");
    assert.ok(back);
    assert.ok(back.classList.contains("ib"));
    assert.equal(back.getAttribute("title"), "Back");
    assert.equal(head.querySelector(".avatar")?.textContent, "G");
    assert.equal(head.querySelector(".name")?.textContent, "GitHub");
    assert.equal(head.querySelector(".user")?.textContent, "Personal");
    const edit = head.querySelectorAll("button").find((b) => b.textContent === "Edit");
    assert.ok(edit);
    assert.ok(edit.classList.contains("btn"));
    click(back);
    await settle();
    assert.equal(h.controller.getState().selectedItem, null);
  } finally {
    h.teardown();
  }
});

test("field rows sit in one card and expose reveal and copy as named icon buttons", async () => {
  const h = await open(github);
  try {
    const cards = h.root.querySelectorAll(".card");
    assert.equal(cards.length, 2);
    assert.deepEqual(
      cards[0]!.querySelectorAll(".drow").map((r) => r.querySelector(".detail-label")?.textContent),
      ["Username", "Password", "Verification Code (TOTP)", "URIs"],
    );
    const password = rowOf(h.root, "Password");
    const reveal = named(password, "Reveal");
    const copy = named(password, "Copy");
    assert.ok(reveal && copy);
    for (const button of [reveal, copy]) {
      assert.ok(button.classList.contains("ib"));
      assert.equal(button.getAttribute("title"), button.getAttribute("aria-label"));
      assert.equal(button.textContent, "");
    }
    assert.ok(reveal.querySelector(".icon-eye"));
    assert.ok(copy.querySelector(".icon-copy"));
    assert.ok(password.querySelector(".detail-value")?.classList.contains("mono"));
    assert.equal(password.querySelector(".detail-value")?.textContent, "••••••••••••");
    const username = rowOf(h.root, "Username");
    assert.ok(named(username, "Copy"));
    assert.equal(named(username, "Reveal"), undefined);
    assert.ok(!username.querySelector(".detail-value")?.classList.contains("mono"));

    click(reveal);
    await settle();
    const after = rowOf(h.root, "Password");
    assert.equal(after.querySelector(".detail-value")?.textContent, "hunter2");
    assert.ok(named(after, "Hide"));
  } finally {
    h.teardown();
  }
});

test("notes have their own card with a named copy button and Fill is the last, block primary button", async () => {
  const h = await open(github);
  try {
    const cards = h.root.querySelectorAll(".card");
    const notes = cards[1]!;
    assert.equal(notes.querySelector(".notes-box")?.textContent, "Recovery codes are in the safe.");
    const copyNotes = named(notes, "Copy Notes");
    assert.ok(copyNotes);
    assert.ok(copyNotes.classList.contains("ib"));
    const buttons = h.root.querySelectorAll("button");
    const fill = buttons[buttons.length - 1]!;
    assert.equal(fill.textContent, "Fill");
    assert.ok(fill.classList.contains("btn-primary"));
    assert.ok(fill.classList.contains("btn-block"));
    assert.equal(h.root.querySelectorAll(".dhead button").some((b) => b.textContent === "Fill"), false);
  } finally {
    h.teardown();
  }
});

test("no Fill on a page that cannot be filled and none for an API credential", async () => {
  const off = await open(github, "chrome://extensions");
  try {
    assert.equal(off.root.querySelectorAll("button").some((b) => b.textContent === "Fill"), false);
  } finally {
    off.teardown();
  }
  const api = await open(credential);
  try {
    assert.equal(api.root.querySelectorAll("button").some((b) => b.textContent === "Fill"), false);
  } finally {
    api.teardown();
  }
});

test("an API credential follows the row pattern and its endpoint opens through a named icon link", async () => {
  const h = await open(credential);
  try {
    const key = rowOf(h.root, "Credential");
    assert.ok(named(key, "Reveal"));
    assert.ok(named(key, "Copy"));
    const endpoint = rowOf(h.root, "Endpoint");
    const link = endpoint.querySelectorAll("a").find((a) => a.getAttribute("href") !== null);
    assert.ok(link);
    assert.equal(link.getAttribute("href"), "https://api.stripe.example/v1");
    assert.equal(link.getAttribute("aria-label"), "Open");
    assert.equal(link.getAttribute("title"), "Open");
    assert.ok(link.classList.contains("ib"));
    assert.ok(link.querySelector(".icon-ext"));
    assert.equal(h.root.querySelector(".detail-view")?.querySelectorAll(".chip").length, 1);
  } finally {
    h.teardown();
  }
});

test("a secure note follows the row pattern for its hidden field and notes", async () => {
  const h = await open(note);
  try {
    const pin = rowOf(h.root, "Pin");
    assert.ok(named(pin, "Reveal"));
    assert.ok(named(pin, "Copy"));
    assert.ok(h.root.querySelector(".notes-box"));
    assert.equal(h.root.querySelector(".detail-view")?.querySelectorAll(".chip").length, 0);
  } finally {
    h.teardown();
  }
});

test("the TOTP row shows the code with its ring and a named copy button, and a tick updates them in place", async () => {
  const h = await open(github);
  try {
    const row = rowOf(h.root, "Verification Code (TOTP)");
    assert.ok(named(row, "Copy TOTP"));
    const container = h.root.querySelector("[data-totp-item]")!;
    const code = h.root.querySelector("[data-totp-code]")!;
    const ring = h.root.querySelector("[data-totp-ring]")!;
    const seconds = h.root.querySelector("[data-totp-seconds]")!;
    assert.ok(container && code && ring && seconds);
    assert.ok(row.querySelector("[data-totp-code]") === code);
    assert.ok(code.classList.contains("mono") || code.classList.contains("totp-code"));
    const before = {
      offset: ring.getAttribute("stroke-dashoffset"),
      seconds: seconds.textContent,
      rootChildren: [...h.root.childNodes],
      rowChildren: [...row.childNodes],
    };

    await h.controller.tickTotp();

    assert.ok(h.root.querySelector("[data-totp-item]") === container);
    assert.ok(h.root.querySelector("[data-totp-code]") === code);
    assert.ok(h.root.querySelector("[data-totp-ring]") === ring);
    assert.ok(h.root.querySelector("[data-totp-seconds]") === seconds);
    assert.notEqual(ring.getAttribute("stroke-dashoffset"), before.offset);
    assert.notEqual(seconds.textContent, before.seconds);
    assert.ok(h.root.childNodes.every((n, i) => n === before.rootChildren[i]));
    assert.ok(row.childNodes.every((n, i) => n === before.rowChildren[i]));
    assert.ok(rowOf(h.root, "Verification Code (TOTP)") === row);
  } finally {
    h.teardown();
  }
});
