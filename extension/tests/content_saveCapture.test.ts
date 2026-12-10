import assert from "node:assert/strict";
import test from "node:test";
import {
  SaveCaptureController,
  evaluateCaptureDecision,
} from "../src/content/saveCapture.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import type { VaultItem, VaultItemSummary } from "../src/shared/types.ts";
import { MockDocument, MockEvent, installDomGlobals } from "./content/domShim.ts";

function makeSummary(id: string, username: string | null): VaultItemSummary {
  return {
    id,
    name: "Example",
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username,
    subtitle: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["uriHost"],
  };
}

function makeItem(id: string, username: string | null, password: string | null): VaultItem {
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
      totp: null,
      uris: [{ uri: "https://app.example.com", matchType: null }],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: "2026-01-01T00:00:00Z",
    creationDate: "2026-01-01T00:00:00Z",
    deletedDate: null,
  };
}

test("evaluateCaptureDecision distinguishes save-new, update-existing, and identical-credential", async () => {
  const stored: VaultItem[] = [makeItem("item-1", "alice@example.com", "old-pass")];
  const send = async <K extends RuntimeRequest["type"]>(
    request: Extract<RuntimeRequest, { type: K }>,
  ): Promise<RuntimeResponseFor<K>> => {
    const req = request as RuntimeRequest;
    if (req.type === "vault:listItemsForUri") {
      return {
        ok: true,
        result: {
          items: stored.map((i) => makeSummary(i.id, i.login?.username ?? null)),
        },
      } as unknown as RuntimeResponseFor<K>;
    }
    if (req.type === "vault:getItem") {
      const item = stored.find((i) => i.id === req.id);
      if (!item) {
        return {
          ok: false,
          error: { code: "notFound", message: "Not found" },
        } as unknown as RuntimeResponseFor<K>;
      }
      return { ok: true, result: { item } } as unknown as RuntimeResponseFor<K>;
    }
    throw new Error(`Unexpected request ${req.type}`);
  };

  const saveDecision = await evaluateCaptureDecision(send, {
    origin: "https://app.example.com",
    title: "Example",
    username: "newuser@example.com",
    password: "fresh-password",
  });
  assert.equal(saveDecision.action, "save");

  const updateDecision = await evaluateCaptureDecision(send, {
    origin: "https://app.example.com",
    title: "Example",
    username: "Alice@Example.com",
    password: "new-password",
  });
  assert.equal(updateDecision.action, "update");
  if (updateDecision.action === "update") {
    assert.equal(updateDecision.existingItem.id, "item-1");
  }

  const identicalDecision = await evaluateCaptureDecision(send, {
    origin: "https://app.example.com",
    title: "Example",
    username: "alice@example.com",
    password: "old-pass",
  });
  assert.equal(identicalDecision.action, "none");
});

test("SaveCaptureController displays Save banner in Shadow DOM and persists via vault:createItem", async () => {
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

    const requests: RuntimeRequest[] = [];
    const send = async <K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> => {
      const req = request as RuntimeRequest;
      requests.push(req);
      if (req.type === "vault:listItemsForUri") {
        return { ok: true, result: { items: [] } } as unknown as RuntimeResponseFor<K>;
      }
      if (req.type === "vault:createItem") {
        return {
          ok: true,
          result: { item: makeItem("created-1", "bob@example.com", "pw-123") },
        } as unknown as RuntimeResponseFor<K>;
      }
      throw new Error(`Unexpected request ${req.type}`);
    };

    const controller = new SaveCaptureController(doc as unknown as Document, {
      sendRuntimeMessage: send,
      isEnabled: () => true,
    });
    controller.attach();

    (userInput as unknown as HTMLInputElement).value = "bob@example.com";
    (passInput as unknown as HTMLInputElement).value = "pw-123";
    form.dispatchEvent(new MockEvent("submit", { bubbles: true, cancelable: true }));

    await new Promise((resolve) => setTimeout(resolve, 20));
    const shadow = controller.getBannerShadowRoot();
    assert.ok(shadow);
    assert.equal(controller.getBannerHost()?.shadowRoot, null);
    assert.ok(shadow.textContent.includes("Save login to Real Coffee?"));

    const saveBtn = shadow.querySelector('[data-action="confirm"]') as HTMLElement | null;
    assert.ok(saveBtn);
    saveBtn.click();

    await new Promise((resolve) => setTimeout(resolve, 20));
    const createReq = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:createItem" }> =>
        r.type === "vault:createItem",
    );
    assert.ok(createReq);
    assert.equal(createReq.item.login?.username, "bob@example.com");
    assert.equal(createReq.item.login?.password, "pw-123");
    assert.equal(controller.isBannerOpen(), false);
    controller.destroy();
  } finally {
    restore();
  }
});

test("SaveCaptureController displays Update banner for changed password and persists via vault:updateItem", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const container = doc.createElement("div");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "text");
    userInput.setAttribute("name", "username");
    const passInput = doc.createElement("input");
    passInput.setAttribute("type", "password");
    const loginBtn = doc.createElement("button");
    loginBtn.textContent = "Sign in";
    container.appendChild(userInput);
    container.appendChild(passInput);
    container.appendChild(loginBtn);
    doc.body.appendChild(container);

    const requests: RuntimeRequest[] = [];
    const send = async <K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> => {
      const req = request as RuntimeRequest;
      requests.push(req);
      if (req.type === "vault:listItemsForUri") {
        return {
          ok: true,
          result: { items: [makeSummary("item-9", "alice@example.com")] },
        } as unknown as RuntimeResponseFor<K>;
      }
      if (req.type === "vault:getItem") {
        return {
          ok: true,
          result: { item: makeItem("item-9", "alice@example.com", "old-pass") },
        } as unknown as RuntimeResponseFor<K>;
      }
      if (req.type === "vault:updateItem") {
        return {
          ok: true,
          result: { item: makeItem("item-9", "alice@example.com", "updated-pass") },
        } as unknown as RuntimeResponseFor<K>;
      }
      throw new Error(`Unexpected request ${req.type}`);
    };

    const controller = new SaveCaptureController(doc as unknown as Document, {
      sendRuntimeMessage: send,
      isEnabled: () => true,
    });
    controller.attach();

    (userInput as unknown as HTMLInputElement).value = "alice@example.com";
    (passInput as unknown as HTMLInputElement).value = "updated-pass";
    userInput.dispatchEvent(new MockEvent("input", { bubbles: true }));
    passInput.dispatchEvent(new MockEvent("input", { bubbles: true }));
    loginBtn.click();

    await new Promise((resolve) => setTimeout(resolve, 20));
    const shadow = controller.getBannerShadowRoot();
    assert.ok(shadow);
    assert.ok(shadow.textContent.includes("Update password for alice@example.com?"));

    const updateBtn = shadow.querySelector('[data-action="confirm"]') as HTMLElement | null;
    assert.ok(updateBtn);
    updateBtn.click();

    await new Promise((resolve) => setTimeout(resolve, 20));
    const updateReq = requests.find(
      (r): r is Extract<RuntimeRequest, { type: "vault:updateItem" }> =>
        r.type === "vault:updateItem",
    );
    assert.ok(updateReq);
    assert.equal(updateReq.item.id, "item-9");
    assert.equal(updateReq.item.login?.password, "updated-pass");
    assert.equal(controller.isBannerOpen(), false);
    controller.destroy();
  } finally {
    restore();
  }
});

test("SaveCaptureController captures SPA fetch login on form removal and supports Not now dismiss", async () => {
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

    const requests: RuntimeRequest[] = [];
    const send = async <K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> => {
      const req = request as RuntimeRequest;
      requests.push(req);
      if (req.type === "vault:listItemsForUri") {
        return { ok: true, result: { items: [] } } as unknown as RuntimeResponseFor<K>;
      }
      throw new Error(`Unexpected request ${req.type}`);
    };

    const controller = new SaveCaptureController(doc as unknown as Document, {
      sendRuntimeMessage: send,
      isEnabled: () => true,
    });
    controller.attach();

    (userInput as unknown as HTMLInputElement).value = "spa@example.com";
    (passInput as unknown as HTMLInputElement).value = "spa-secret";
    userInput.dispatchEvent(new MockEvent("input", { bubbles: true }));
    passInput.dispatchEvent(new MockEvent("input", { bubbles: true }));
    form.remove();

    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(controller.isBannerOpen(), true);
    const dismissBtn = controller
      .getBannerShadowRoot()
      ?.querySelector('[data-action="dismiss"]') as HTMLElement | null;
    assert.ok(dismissBtn);
    dismissBtn.click();

    assert.equal(controller.isBannerOpen(), false);
    assert.equal(
      requests.some((r) => r.type === "vault:createItem"),
      false,
    );
    controller.destroy();
  } finally {
    restore();
  }
});
