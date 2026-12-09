import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import {
  MockDocument,
  MockElement,
  MockEvent,
  MockHTMLFormElement,
  MockHTMLInputElement,
  MockHTMLSelectElement,
  installDomGlobals,
} from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

interface Harness {
  root: MockElement;
  tokens: string[];
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
}

async function mountTwoFactor(): Promise<Harness> {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const tokens: string[] = [];
  const mock = createMockPopupEnv({
    status: {
      status: "signedOut",
      transport: "wasm",
      nativeAvailable: false,
      email: null,
      baseUrl: null,
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    onMessage: async (req) => {
      if (req.type !== "vault:signIn") {
        return undefined;
      }
      if (!req.twoFactor) {
        return {
          ok: true,
          result: {
            status: "twoFactorRequired",
            challenge: {
              providers: [0, 3],
              providerData: {},
              error: null,
              errorDescription: null,
              supportsTotp: true,
            },
          },
        };
      }
      tokens.push(req.twoFactor.token);
      return { ok: false, error: { code: "authFailed", message: "rejected" } };
    },
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
  await controller.initialize();
  await controller.signIn({
    baseUrl: "https://vault.example",
    email: "alice@example.com",
    masterPassword: "super-secret-password",
  });
  await settle();
  return {
    root,
    tokens,
    teardown: () => {
      unmount();
      g.document = prevDocument;
      restore();
    },
  };
}

function codeField(root: MockElement): MockHTMLInputElement {
  const found = root.querySelector("#twofa-code");
  assert.ok(found instanceof MockHTMLInputElement, "#twofa-code not rendered");
  return found;
}

function providerField(root: MockElement): MockHTMLSelectElement {
  const found = root.querySelector("#twofa-provider");
  assert.ok(found instanceof MockHTMLSelectElement, "#twofa-provider not rendered");
  return found;
}

function paste(input: MockHTMLInputElement, value: string): string {
  input.value = value;
  input.dispatchEvent(new MockEvent("input", { bubbles: true }));
  return input.value;
}

async function submit(root: MockElement): Promise<void> {
  const form = codeField(root).closest("form");
  assert.ok(form instanceof MockHTMLFormElement, "form not found");
  form.submit();
  await settle();
}

test("authenticator app: pasted codes keep digits only and collapse a doubled code", async () => {
  const h = await mountTwoFactor();
  try {
    providerField(h.root).value = "0";
    const input = codeField(h.root);
    assert.equal(paste(input, "123456"), "123456");
    assert.equal(paste(input, "123 456"), "123456");
    assert.equal(paste(input, "123456123456"), "123456");
    assert.equal(paste(input, "123 456 123 456"), "123456");
  } finally {
    h.teardown();
  }
});

test("authenticator app: submitting a doubled code sends the six-digit token", async () => {
  const h = await mountTwoFactor();
  try {
    providerField(h.root).value = "0";
    const input = codeField(h.root);
    input.value = "123456123456";
    await submit(h.root);
    assert.deepEqual(h.tokens, ["123456"]);
  } finally {
    h.teardown();
  }
});

test("authenticator app: other lengths are left as typed", async () => {
  const h = await mountTwoFactor();
  try {
    providerField(h.root).value = "0";
    const input = codeField(h.root);
    assert.equal(paste(input, "12345"), "12345");
    assert.equal(paste(input, "123456123457"), "123456123457");
    assert.equal(paste(input, "1234561"), "1234561");
    input.value = "12345";
    await submit(h.root);
    assert.deepEqual(h.tokens, ["12345"]);
  } finally {
    h.teardown();
  }
});

test("YubiKey provider: the pasted value is not changed", async () => {
  const h = await mountTwoFactor();
  try {
    providerField(h.root).value = "3";
    const input = codeField(h.root);
    assert.equal(paste(input, "123456123456"), "123456123456");
    assert.equal(paste(input, "cccccc ccccc"), "cccccc ccccc");
    input.value = "123456123456";
    await submit(h.root);
    assert.deepEqual(h.tokens, ["123456123456"]);
  } finally {
    h.teardown();
  }
});
