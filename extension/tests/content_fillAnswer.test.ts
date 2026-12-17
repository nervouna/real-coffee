import assert from "node:assert/strict";
import test from "node:test";
import { ContentController } from "../src/content/controller.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import type { VaultItem } from "../src/shared/types.ts";
import { MockDocument, installDomGlobals } from "./content/domShim.ts";

const item: VaultItem = {
  id: "item-1",
  organizationId: null,
  folderId: null,
  cipherType: "login",
  name: "Example",
  notes: null,
  favorite: false,
  reprompt: null,
  fields: [],
  login: {
    username: "alice@example.com",
    password: "pw-1",
    totp: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
  },
  secureNote: null,
  card: null,
  identity: null,
  revisionDate: null,
  creationDate: null,
  deletedDate: null,
};

async function send<K extends RuntimeRequest["type"]>(
  request: Extract<RuntimeRequest, { type: K }>,
): Promise<RuntimeResponseFor<K>> {
  const req = request as RuntimeRequest;
  if (req.type === "vault:getItem") {
    return { ok: true, result: { item } } as unknown as RuntimeResponseFor<K>;
  }
  throw new Error(`Unexpected request ${req.type}`);
}

function loginForm(doc: MockDocument): void {
  const form = doc.createElement("form");
  const user = doc.createElement("input");
  user.setAttribute("type", "email");
  const pass = doc.createElement("input");
  pass.setAttribute("type", "password");
  form.appendChild(user);
  form.appendChild(pass);
  doc.body.appendChild(form);
}

test("fillCredentials answers nothing filled on a page without a detected form", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: send,
    });
    const filled = await controller.handlePushMessage({
      type: "content:fillCredentials",
      itemId: "item-1",
      username: "alice@example.com",
      password: "pw-1",
      totp: null,
    });
    assert.equal(filled, false);
    controller.destroy();
  } finally {
    restore();
  }
});

test("fillCredentials by item id answers nothing filled without a detected form", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: send,
    });
    const filled = await controller.handlePushMessage({
      type: "content:fillCredentials",
      itemId: "item-1",
    });
    assert.equal(filled, false);
    controller.destroy();
  } finally {
    restore();
  }
});

test("fillCredentials answers filled when a login form took a value", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    loginForm(doc);
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: send,
    });
    const filled = await controller.handlePushMessage({
      type: "content:fillCredentials",
      itemId: "item-1",
      username: "alice@example.com",
      password: "pw-1",
      totp: null,
    });
    assert.equal(filled, true);
    controller.destroy();
  } finally {
    restore();
  }
});

test("fillCredentials by item id answers filled when a login form took a value", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    loginForm(doc);
    const controller = new ContentController({
      doc: doc as unknown as Document,
      sendRuntimeMessage: send,
    });
    const filled = await controller.handlePushMessage({
      type: "content:fillCredentials",
      itemId: "item-1",
    });
    assert.equal(filled, true);
    controller.destroy();
  } finally {
    restore();
  }
});
