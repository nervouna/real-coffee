import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../src/shared/types.ts";
import { MockDocument, installDomGlobals } from "./content/domShim.ts";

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

function makeSummary(id: string, name: string, username: string, hasTotp = false): VaultItemSummary {
  return {
    id,
    name,
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username,
    subtitle: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp,
    score: 100,
    domainMatched: true,
    matchedFields: ["uriHost"],
  };
}

function makeItem(id: string, username: string, password: string, totp: string | null = null): VaultItem {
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
      username,
      password,
      totp,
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

test("quick-fill fills immediately and auto-copies TOTP when unlocked with single match", async () => {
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

    const copied: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: { items: [makeSummary("item-1", "Example", "alice@example.com", true)] },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getItem") {
          return {
            ok: true,
            result: { item: makeItem("item-1", "alice@example.com", "pw-1", "JBSWY3DPEHPK3PXP") },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:generateTotp") {
          return {
            ok: true,
            result: { code: "998877", periodSeconds: 30, remainingSeconds: 20 },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "clipboard:copy") {
          copied.push(req.text);
          return {
            ok: true,
            result: { copied: true, clearScheduled: true },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal((userInput as unknown as HTMLInputElement).value, "alice@example.com");
    assert.equal((passInput as unknown as HTMLInputElement).value, "pw-1");
    assert.deepEqual(copied, ["998877"]);
    assert.equal(controller.getToastMessage(), "Copied TOTP code");
    controller.destroy();
  } finally {
    restore();
  }
});

test("quick-fill opens Shadow DOM picker when unlocked with multiple matches", async () => {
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

    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: {
              items: [
                makeSummary("item-1", "Work", "alice@work.io", false),
                makeSummary("item-2", "Personal", "alice@home.io", true),
              ],
            },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal(controller.isDropdownOpen(), true);
    assert.equal((userInput as unknown as HTMLInputElement).value, "");
    controller.destroy();
  } finally {
    restore();
  }
});

test("quick-fill triggers Touch ID unlock when locked in Native mode and fills on success", async () => {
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

    let locked = true;
    const called: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        called.push(req.type);
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return {
            ok: true,
            result: makeStatus({ status: locked ? "locked" : "unlocked" }),
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:unlockWithBiometrics") {
          locked = false;
          return {
            ok: true,
            result: makeStatus({ status: "unlocked" }),
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: { items: [makeSummary("item-1", "Example", "alice@example.com", false)] },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getItem") {
          return {
            ok: true,
            result: { item: makeItem("item-1", "alice@example.com", "pw-biometric") },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:requestQuickFill") {
          return {
            ok: false,
            error: { code: "forbidden", message: "No quick fill is pending for this tab" },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.ok(called.includes("vault:unlockWithBiometrics"));
    assert.equal((userInput as unknown as HTMLInputElement).value, "alice@example.com");
    assert.equal((passInput as unknown as HTMLInputElement).value, "pw-biometric");
    controller.destroy();
  } finally {
    restore();
  }
});

test("quick-fill after unlock with no own match asks the router once to re-run frame matching", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    let locked = true;
    const called: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        called.push(req.type);
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return {
            ok: true,
            result: makeStatus({ status: locked ? "locked" : "unlocked" }),
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:unlockWithBiometrics") {
          locked = false;
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return { ok: true, result: { items: [] } } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:requestQuickFill") {
          return { ok: true, result: { frameIds: [2] } } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal(called.filter((type) => type === "vault:requestQuickFill").length, 1);
    controller.destroy();
  } finally {
    restore();
  }
});

test("quick-fill after unlock hands back to the router even when the top URL matches", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    let locked = true;
    const called: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        called.push(req.type);
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return {
            ok: true,
            result: makeStatus({ status: locked ? "locked" : "unlocked" }),
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:unlockWithBiometrics") {
          locked = false;
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: { items: [makeSummary("item-1", "Example", "alice@example.com", false)] },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:requestQuickFill") {
          return { ok: true, result: { frameIds: [0, 2] } } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal(called.filter((type) => type === "vault:requestQuickFill").length, 1);
    assert.ok(!called.includes("vault:getItem"));
    controller.destroy();
  } finally {
    restore();
  }
});

test("quick-fill opens Vault Locked dropdown when locked in WASM mode", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const form = doc.createElement("form");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "email");
    form.appendChild(userInput);
    doc.body.appendChild(form);

    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return {
            ok: true,
            result: makeStatus({
              status: "locked",
              transport: "wasm",
              nativeAvailable: false,
              canUnlockWithBiometrics: false,
            }),
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({ type: "content:quickFill" });
    assert.equal(controller.isDropdownOpen(), true);
    controller.destroy();
  } finally {
    restore();
  }
});

test("content:fillCredentials fills target form and copies provided TOTP", async () => {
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

    const copied: string[] = [];
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "clipboard:copy") {
          copied.push(req.text);
          return {
            ok: true,
            result: { copied: true, clearScheduled: true },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.handlePushMessage({
      type: "content:fillCredentials",
      itemId: "item-5",
      username: "popup@example.com",
      password: "popup-password",
      totp: "445566",
    });

    assert.equal((userInput as unknown as HTMLInputElement).value, "popup@example.com");
    assert.equal((passInput as unknown as HTMLInputElement).value, "popup-password");
    assert.deepEqual(copied, ["445566"]);
    assert.equal(controller.getToastMessage(), "Copied TOTP code");
    controller.destroy();
  } finally {
    restore();
  }
});

test("focusing login input opens inline dropdown when showInlineMenu is enabled", async () => {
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

    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "vault:getSettings") {
          return { ok: true, result: DEFAULT_SETTINGS } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listItemsForUri") {
          return {
            ok: true,
            result: { items: [makeSummary("item-1", "Example", "alice@example.com", false)] },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });

    await controller.start();
    userInput.focus();
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(controller.isDropdownOpen(), true);
    controller.destroy();
  } finally {
    restore();
  }
});
