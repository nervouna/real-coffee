import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { renderVaultItemsListInto } from "../src/popup/views/vaultView.ts";
import type { VaultItem } from "../src/shared/types.ts";
import { MockDocument, MockElement, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv, makeSummary } from "./popup/mockEnv.ts";

function note(id: string, name: string): VaultItem {
  return {
    id,
    organizationId: null,
    folderId: null,
    cipherType: "secureNote",
    name,
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: null,
    secureNote: { noteType: 0 },
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
  };
}

function allElements(root: MockElement): MockElement[] {
  return [root, ...root.children.flatMap(allElements)];
}

test("a row whose subtitle is null renders an empty subtitle element and no type label text", async () => {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  g.document = new MockDocument();
  try {
    const withSubtitle = note("n1", "Sparkle key");
    const withoutSubtitle = note("n2", "Empty note");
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
      items: [withSubtitle, withoutSubtitle],
    });
    const controller = new PopupController(mock.env);
    await controller.initialize();
    const state = {
      ...controller.getState(),
      searchLoading: false,
      searchQuery: "",
      typeFilter: "all",
      folderFilter: null,
      searchResults: [
        { ...makeSummary(withSubtitle), subtitle: "first visible field" },
        { ...makeSummary(withoutSubtitle), subtitle: null },
      ],
    } as ReturnType<typeof controller.getState>;
    const container = new MockDocument().createElement("div") as unknown as MockElement;
    renderVaultItemsListInto(container as unknown as HTMLElement, state, controller);

    const subs = allElements(container).filter((node) => node.classList.contains("vault-row-sub"));
    assert.deepEqual(
      subs.map((node) => node.textContent),
      ["first visible field", ""],
    );
  } finally {
    g.document = prevDocument;
    restore();
  }
});
