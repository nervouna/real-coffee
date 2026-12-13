import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { renderVaultView } from "../src/popup/views/vaultView.ts";
import type { VaultItem } from "../src/shared/types.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockTextNode,
  installDomGlobals,
} from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const SECRET = "sk-live-secret-999";
const FIELD_NAME = "API Key";

const hiddenFieldNote: VaultItem = {
  id: "note-hidden-1",
  organizationId: null,
  folderId: null,
  cipherType: "secureNote",
  name: "Deploy Credentials",
  notes: null,
  favorite: false,
  reprompt: null,
  fields: [{ name: FIELD_NAME, fieldType: "hidden", value: SECRET, linkedId: null }],
  login: null,
  secureNote: { noteType: 0 },
  card: null,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

function allElements(root: MockElement): MockElement[] {
  return [root, ...root.children.flatMap(allElements)];
}

function chips(root: MockElement): MockElement[] {
  return allElements(root).filter((node) => node.classList.contains("chip"));
}

function labels(root: MockElement): string[] {
  return allElements(root)
    .filter((node) => node.classList.contains("detail-label"))
    .map((node) => node.textContent);
}

function findButton(root: MockElement, text: string): MockElement {
  const found = allElements(root).find(
    (node) => node.tagName === "BUTTON" && (node.getAttribute("aria-label") ?? node.textContent) === text,
  );
  assert.ok(found, `button ${text} not rendered`);
  return found;
}

test("a Secure Note with a hidden custom field renders as an ordinary masked, revealable Secure Note", async () => {
  const restore = installDomGlobals();
  const doc = new MockDocument();
  (doc as unknown as { createTextNode: (data: string) => MockTextNode }).createTextNode = (
    data,
  ) => new MockTextNode(data);
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  g.document = doc;
  try {
    const mock = createMockPopupEnv({
      status: {
        status: "unlocked",
        transport: "wasm",
        nativeAvailable: false,
        email: "alice@example.com",
        baseUrl: "https://vault.example",
        canUnlockWithBiometrics: false,
        lastSyncAt: null,
        version: null,
      },
      items: [hiddenFieldNote],
    });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    await controller.openItemDetail(hiddenFieldNote.id);

    const masked = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    const maskedText = masked.textContent;
    assert.ok(maskedText.includes("Deploy Credentials"));
    assert.deepEqual(labels(masked), [FIELD_NAME]);
    assert.ok(maskedText.includes("••••••••"));
    assert.ok(!maskedText.includes(SECRET));
    assert.equal(chips(masked).length, 0);

    findButton(masked, "Reveal").dispatchEvent(new MockEvent("click", { bubbles: true }));
    const revealed = renderVaultView(controller.getState(), controller) as unknown as MockElement;
    assert.ok(revealed.textContent.includes(SECRET));
    assert.equal(chips(revealed).length, 0);
    findButton(revealed, "Copy").dispatchEvent(new MockEvent("click", { bubbles: true }));
    await new Promise((resolve) => setImmediate(resolve));
    assert.ok(
      mock.calls.runtimeRequests.some((r) => r.type === "clipboard:copy" && r.text === SECRET),
    );
  } finally {
    g.document = prevDocument;
    restore();
  }
});
