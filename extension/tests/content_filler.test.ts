import assert from "node:assert/strict";
import test from "node:test";
import { fillCredentials, fillVaultItem, setNativeInputValue } from "../src/content/filler.ts";
import { ShadowToast } from "../src/content/shadowUi.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import type { VaultItem } from "../src/shared/types.ts";
import { MockDocument, MockHTMLInputElement, installDomGlobals } from "./content/domShim.ts";

function makeVaultItem(overrides: Partial<VaultItem> = {}): VaultItem {
  return {
    id: "item-42",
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
      password: "super-secret-password",
      totp: "JBSWY3DPEHPK3PXP",
      uris: [{ uri: "https://app.example.com", matchType: null }],
    },
    secureNote: null,
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...overrides,
  };
}

test("setNativeInputValue invokes HTMLInputElement.prototype setter and dispatches input, change, blur", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const input = doc.createElement("input") as unknown as MockHTMLInputElement;
    let instanceSetterCalled = false;
    let trackedValue = "";

    Object.defineProperty(input, "value", {
      configurable: true,
      get() {
        return Object.getOwnPropertyDescriptor(MockHTMLInputElement.prototype, "value")?.get?.call(this) ?? "";
      },
      set(val: string) {
        instanceSetterCalled = true;
        trackedValue = val;
      },
    });

    const events: string[] = [];
    input.addEventListener("input", () => {
      events.push(`input:${input.value}`);
    });
    input.addEventListener("change", () => {
      events.push(`change:${input.value}`);
    });
    input.addEventListener("blur", () => {
      events.push(`blur:${input.value}`);
    });

    setNativeInputValue(input as unknown as HTMLInputElement, "alice@example.com");

    assert.equal(instanceSetterCalled, false);
    assert.equal(trackedValue, "");
    assert.equal(input.value, "alice@example.com");
    assert.deepEqual(events, [
      "input:alice@example.com",
      "change:alice@example.com",
      "blur:alice@example.com",
    ]);
  } finally {
    restore();
  }
});

test("fillVaultItem fills credentials, generates & copies TOTP, and shows Shadow DOM toast", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const formEl = doc.createElement("form");
    const userInput = doc.createElement("input");
    userInput.setAttribute("type", "email");
    const passInput = doc.createElement("input");
    passInput.setAttribute("type", "password");
    formEl.appendChild(userInput);
    formEl.appendChild(passInput);
    doc.body.appendChild(formEl);

    const toast = new ShadowToast(doc as unknown as Document);
    const requests: RuntimeRequest[] = [];
    const send = async <K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> => {
      requests.push(request);
      if (request.type === "vault:generateTotp") {
        return {
          ok: true,
          result: { code: "654321", periodSeconds: 30, remainingSeconds: 18 },
        } as RuntimeResponseFor<K>;
      }
      if (request.type === "clipboard:copy") {
        return {
          ok: true,
          result: { copied: true, clearScheduled: true },
        } as RuntimeResponseFor<K>;
      }
      throw new Error(`Unexpected request ${request.type}`);
    };

    const result = await fillVaultItem(
      { sendRuntimeMessage: send, toast },
      {
        form: formEl as unknown as HTMLFormElement,
        usernameField: userInput as unknown as HTMLInputElement,
        passwordField: passInput as unknown as HTMLInputElement,
        newPasswordField: null,
        totpField: null,
        allFields: [userInput as unknown as HTMLInputElement, passInput as unknown as HTMLInputElement],
        kind: "login",
      },
      makeVaultItem(),
    );

    assert.equal(result.filledUsername, true);
    assert.equal(result.filledPassword, true);
    assert.equal(result.copiedTotp, true);
    assert.equal((userInput as unknown as HTMLInputElement).value, "alice@example.com");
    assert.equal((passInput as unknown as HTMLInputElement).value, "super-secret-password");
    assert.deepEqual(
      requests.map((r) => r.type),
      ["vault:generateTotp", "clipboard:copy"],
    );
    assert.equal(
      (requests[1] as Extract<RuntimeRequest, { type: "clipboard:copy" }>).text,
      "654321",
    );
    assert.equal(toast.getHostElement()?.shadowRoot, null);
    assert.equal(toast.getMessage(), "Copied TOTP code");
    toast.destroy();
  } finally {
    restore();
  }
});

test("fillCredentials fills username, password, and totpField when present", () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const userInput = doc.createElement("input");
    const passInput = doc.createElement("input");
    const totpInput = doc.createElement("input");
    const res = fillCredentials({
      form: {
        form: null,
        usernameField: userInput as unknown as HTMLInputElement,
        passwordField: passInput as unknown as HTMLInputElement,
        newPasswordField: null,
        totpField: totpInput as unknown as HTMLInputElement,
        allFields: [],
        kind: "login",
      },
      username: "bob",
      password: "pw",
      totp: "112233",
    });

    assert.equal(res.filledUsername, true);
    assert.equal(res.filledPassword, true);
    assert.equal(res.filledTotp, true);
    assert.equal((totpInput as unknown as HTMLInputElement).value, "112233");
  } finally {
    restore();
  }
});
