import assert from "node:assert/strict";
import test from "node:test";
import { InlineDropdown } from "../src/content/inlineDropdown.ts";
import type { VaultItemSummary } from "../src/shared/types.ts";
import {
  MockDocument,
  MockKeyboardEvent,
  installDomGlobals,
} from "./content/domShim.ts";

function makeSummary(overrides: Partial<VaultItemSummary> = {}): VaultItemSummary {
  return {
    id: "item-1",
    name: "Example",
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username: "alice@example.com",
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["uriHost"],
    ...overrides,
  };
}

test("InlineDropdown renders inside closed Shadow DOM and anchors below input", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input");
    input.setAttribute("type", "email");
    (input as unknown as { setRect(r: { top: number; left: number; width: number; height: number }): void }).setRect({
      top: 50,
      left: 30,
      width: 240,
      height: 36,
    });
    doc.body.appendChild(input);

    const selected: VaultItemSummary[] = [];
    const dropdown = new InlineDropdown(doc as unknown as Document, {
      onSelectItem: (item) => {
        selected.push(item);
      },
      onUnlockBiometrics: () => {},
      onLockedAction: () => {},
    });

    dropdown.openForItems(input as unknown as HTMLInputElement, [
      makeSummary({ id: "1", name: "Work", username: "alice@work.io", hasTotp: true }),
      makeSummary({ id: "2", name: "Personal", username: "alice@home.io", hasTotp: false }),
    ]);

    assert.equal(dropdown.isOpen(), true);
    const host = dropdown.getHostElement();
    assert.ok(host);
    assert.equal(host.shadowRoot, null);
    assert.equal(host.style.top, "90px");
    assert.equal(host.style.left, "30px");

    const shadow = dropdown.getShadowRoot();
    assert.ok(shadow);
    const rows = shadow.querySelectorAll('[role="option"]');
    assert.equal(rows.length, 2);
    assert.ok(rows[0]?.textContent.includes("Work"));
    assert.ok(rows[0]?.textContent.includes("alice@work.io"));
    assert.ok(rows[0]?.textContent.includes("TOTP"));
    assert.equal(rows[1]?.textContent.includes("TOTP"), false);

    (rows[1] as HTMLElement | undefined)?.click();
    assert.equal(selected.length, 1);
    assert.equal(selected[0]?.id, "2");
    assert.equal(dropdown.isOpen(), false);
    dropdown.destroy();
  } finally {
    restore();
  }
});

test("InlineDropdown supports ArrowDown, ArrowUp, Enter, and Escape keyboard navigation", () => {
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

    dropdown.openForItems(input as unknown as HTMLInputElement, [
      makeSummary({ id: "first", name: "First" }),
      makeSummary({ id: "second", name: "Second" }),
      makeSummary({ id: "third", name: "Third" }),
    ]);

    assert.equal(dropdown.getActiveIndex(), 0);
    assert.equal(
      dropdown.handleKeyDown(new MockKeyboardEvent("keydown", { key: "ArrowDown" }) as unknown as KeyboardEvent),
      true,
    );
    assert.equal(dropdown.getActiveIndex(), 1);
    assert.equal(
      dropdown.handleKeyDown(new MockKeyboardEvent("keydown", { key: "ArrowDown" }) as unknown as KeyboardEvent),
      true,
    );
    assert.equal(dropdown.getActiveIndex(), 2);
    assert.equal(
      dropdown.handleKeyDown(new MockKeyboardEvent("keydown", { key: "ArrowUp" }) as unknown as KeyboardEvent),
      true,
    );
    assert.equal(dropdown.getActiveIndex(), 1);
    assert.equal(
      dropdown.handleKeyDown(new MockKeyboardEvent("keydown", { key: "Enter" }) as unknown as KeyboardEvent),
      true,
    );
    assert.deepEqual(selected, ["second"]);
    assert.equal(dropdown.isOpen(), false);

    dropdown.openForItems(input as unknown as HTMLInputElement, [makeSummary({ id: "only" })]);
    assert.equal(
      dropdown.handleKeyDown(new MockKeyboardEvent("keydown", { key: "Escape" }) as unknown as KeyboardEvent),
      true,
    );
    assert.equal(dropdown.isOpen(), false);
    dropdown.destroy();
  } finally {
    restore();
  }
});

test("InlineDropdown renders Touch ID CTA in native locked mode and Vault Locked CTA in WASM locked mode", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input");
    doc.body.appendChild(input);

    let biometricsClicks = 0;
    let wasmClicks = 0;
    const dropdown = new InlineDropdown(doc as unknown as Document, {
      onSelectItem: () => {},
      onUnlockBiometrics: () => {
        biometricsClicks += 1;
      },
      onLockedAction: () => {
        wasmClicks += 1;
      },
    });

    dropdown.openLocked(input as unknown as HTMLInputElement, "biometrics");
    let actionRow = dropdown.getShadowRoot()?.querySelector('[role="option"]') as HTMLElement | null;
    assert.ok(actionRow);
    assert.ok(actionRow.textContent.includes("Unlock with Touch ID"));
    actionRow.click();
    assert.equal(biometricsClicks, 1);
    assert.equal(wasmClicks, 0);

    dropdown.openLocked(input as unknown as HTMLInputElement, "wasm");
    actionRow = dropdown.getShadowRoot()?.querySelector('[role="option"]') as HTMLElement | null;
    assert.ok(actionRow);
    assert.ok(actionRow.textContent.includes("Vault Locked"));
    actionRow.click();
    assert.equal(wasmClicks, 1);

    dropdown.destroy();
  } finally {
    restore();
  }
});
