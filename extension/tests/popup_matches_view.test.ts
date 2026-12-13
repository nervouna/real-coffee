import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultItem, VaultStatus } from "../src/shared/types.ts";
import { MockDocument, MockElement, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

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

function login(id: string, name: string, username: string | null, totp: string | null, reprompt: number | null): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "login",
    name,
    notes: null,
    favorite: false,
    reprompt,
    fields: [],
    login: { username, password: `${id}-secret`, totp, uris: [{ uri: "https://github.com/login", matchType: 0 }] },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

const first = login("m-1", "GitHub", "octocat", "JBSWY3DPEHPK3PXP", null);
const second = login("m-2", "GitHub (work)", "work-user", null, 1);

interface Harness {
  root: MockElement;
  controller: PopupController;
  requests: Array<{ type: string; text?: string }>;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
}

async function mount(url: string | null, matches: VaultItem[]): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status: unlocked,
    activeTab: { id: 5, url, title: "tab" },
    items: matches,
    matches: matches.map((item) => makeSummary(item, true)),
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await settle();
  await settle();
  return {
    root,
    controller,
    requests: mock.calls.runtimeRequests as Array<{ type: string; text?: string }>,
    teardown: () => {
      unmount();
      g.document = prevDocument;
      restore();
    },
  };
}

function rows(root: MockElement): MockElement[] {
  return root.querySelectorAll(".item");
}

function buttonByLabel(row: MockElement, label: string): MockElement | undefined {
  return row.querySelectorAll("button").find((b) => b.getAttribute("aria-label") === label);
}

test("each match row has named copy buttons and a Fill button, primary on the first only", async () => {
  const h = await mount("https://github.com/login", [first, second]);
  try {
    const list = rows(h.root);
    assert.equal(list.length, 2);
    for (const row of list) {
      for (const label of ["Copy username", "Copy password"]) {
        const button = buttonByLabel(row, label);
        assert.ok(button, `${label} missing`);
        assert.equal(button.getAttribute("title"), label);
        assert.ok(button.classList.contains("ib"));
      }
      const fills = row.querySelectorAll("button").filter((b) => b.textContent === "Fill");
      assert.equal(fills.length, 1);
    }
    const fillOf = (row: MockElement) => row.querySelectorAll("button").find((b) => b.textContent === "Fill")!;
    assert.ok(fillOf(list[0]!).classList.contains("btn-primary"));
    assert.ok(!fillOf(list[1]!).classList.contains("btn-primary"));
  } finally {
    h.teardown();
  }
});

test("a reprompt item's row carries the lock glyph and others do not", async () => {
  const h = await mount("https://github.com/login", [first, second]);
  try {
    const [a, b] = rows(h.root);
    assert.equal(a!.querySelectorAll(".icon-lock").length, 0);
    assert.equal(b!.querySelectorAll(".icon-lock").length, 1);
  } finally {
    h.teardown();
  }
});

test("the copy buttons copy the username and the password", async () => {
  const h = await mount("https://github.com/login", [first]);
  try {
    const [row] = rows(h.root);
    buttonByLabel(row!, "Copy username")!.click();
    await settle();
    buttonByLabel(row!, "Copy password")!.click();
    await settle();
    const copied = h.requests.filter((r) => r.type === "clipboard:copy").map((r) => r.text);
    assert.ok(copied.includes("octocat"));
    assert.ok(copied.includes("m-1-secret"));
  } finally {
    h.teardown();
  }
});

test("the site line shows the host and the match count", async () => {
  const h = await mount("https://github.com/login", [first, second]);
  try {
    assert.equal(h.root.querySelector(".site-host")?.textContent, "github.com");
    assert.equal(h.root.querySelector(".site-count")?.textContent, "2");
  } finally {
    h.teardown();
  }
});

test("a TOTP tick updates the code and the ring without replacing the row's elements", async () => {
  const h = await mount("https://github.com/login", [first, second]);
  try {
    const [row] = rows(h.root);
    const code = row!.querySelector("[data-totp-code]")!;
    const ring = row!.querySelector("[data-totp-ring]")!;
    const seconds = row!.querySelector("[data-totp-seconds]")!;
    const container = row!.querySelector("[data-totp-item]")!;
    assert.ok(code && ring && seconds && container);
    assert.ok(code.classList.contains("totp-code"));
    const before = {
      offset: ring.getAttribute("stroke-dashoffset"),
      seconds: seconds.textContent,
      rootChildren: [...h.root.childNodes],
      rowChildren: [...row!.childNodes],
    };

    await h.controller.tickTotp();

    assert.ok(h.root.querySelector("[data-totp-item]") === container);
    assert.ok(h.root.querySelector("[data-totp-code]") === code);
    assert.ok(h.root.querySelector("[data-totp-ring]") === ring);
    assert.ok(h.root.querySelector("[data-totp-seconds]") === seconds);
    assert.ok(rows(h.root)[0] === row);
    assert.notEqual(ring.getAttribute("stroke-dashoffset"), before.offset);
    assert.notEqual(seconds.textContent, before.seconds);
    assert.ok(h.root.childNodes.every((n, i) => n === before.rootChildren[i]));
    assert.ok(row!.childNodes.every((n, i) => n === before.rowChildren[i]));
  } finally {
    h.teardown();
  }
});
