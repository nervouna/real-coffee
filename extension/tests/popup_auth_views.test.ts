import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { mountPopup } from "../src/popup/index.ts";
import type { VaultStatus } from "../src/shared/types.ts";
import { MockDocument, MockElement, installDomGlobals } from "./content/domShim.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

const lockedNative: VaultStatus = {
  status: "locked",
  transport: "native",
  nativeAvailable: true,
  email: "alice@example.com",
  baseUrl: "https://vault.example.com/path",
  canUnlockWithBiometrics: true,
  lastSyncAt: null,
  version: null,
};

const lockedWasm: VaultStatus = {
  ...lockedNative,
  transport: "wasm",
  nativeAvailable: false,
  canUnlockWithBiometrics: false,
};

const signedOut: VaultStatus = {
  status: "signedOut",
  transport: "wasm",
  nativeAvailable: false,
  email: null,
  baseUrl: null,
  canUnlockWithBiometrics: false,
  lastSyncAt: null,
  version: null,
};

interface Harness {
  root: MockElement;
  controller: PopupController;
  teardown: () => void;
}

async function settle(): Promise<void> {
  await new Promise((resolve) => setImmediate(resolve));
}

function mount(status: VaultStatus, twoFactorErrorDescription: string | null = null): Harness {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("div");
  doc.body.appendChild(root);
  const mock = createMockPopupEnv({
    status,
    items: [],
    onMessage: async (req) => {
      if (req.type === "vault:unlockWithBiometrics") {
        return { ok: false, error: { code: "biometricsCancelled", message: "cancelled" } };
      }
      if (req.type === "vault:signIn" && !req.twoFactor) {
        return {
          ok: true,
          result: {
            status: "twoFactorRequired",
            challenge: {
              providers: [0, 3],
              providerData: {},
              error: null,
              errorDescription: twoFactorErrorDescription,
              supportsTotp: true,
            },
          },
        };
      }
      return undefined;
    },
  });
  const controller = new PopupController(mock.env);
  const unmount = mountPopup(root as unknown as HTMLElement, controller);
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

function buttons(root: MockElement): MockElement[] {
  return root.querySelectorAll("button");
}

function button(root: MockElement, text: string): MockElement {
  const found = buttons(root).find((b) => b.textContent.trim() === text);
  assert.ok(found, `no button "${text}"`);
  return found;
}

test("unlock view shows avatar initial, signed-in email and server host", async () => {
  const h = mount(lockedWasm);
  try {
    await settle();
    assert.equal(h.root.querySelectorAll("section.auth-card").length, 1);
    assert.equal(h.root.querySelector(".avatar-lg")?.textContent, "A");
    assert.equal(h.root.querySelector(".who-email")?.textContent, "alice@example.com");
    assert.equal(h.root.querySelector(".who-server")?.textContent, "vault.example.com");
    assert.equal(h.root.querySelectorAll("input[type=password]").length, 1);
    const unlock = button(h.root, "Unlock");
    assert.ok(unlock.classList.contains("btn-primary"));
    assert.ok(unlock.classList.contains("btn-block"));
    assert.equal(h.root.querySelectorAll(".icon-finger").length, 0);
  } finally {
    h.teardown();
  }
});

test("native unlock offers Touch ID as a block secondary button with the finger icon", async () => {
  const h = mount(lockedNative);
  try {
    await settle();
    const touch = button(h.root, "Unlock with Touch ID");
    assert.ok(touch.classList.contains("btn-block"));
    assert.ok(!touch.classList.contains("btn-primary"));
    assert.equal(touch.querySelectorAll(".icon.icon-finger").length, 1);
    assert.ok(button(h.root, "Unlock").classList.contains("btn-primary"));
  } finally {
    h.teardown();
  }
});

test("sign-in view is a centred card with labelled fields and a block primary button", async () => {
  const h = mount(signedOut);
  try {
    await settle();
    assert.equal(h.root.querySelectorAll("section.auth-card").length, 1);
    assert.equal(h.root.querySelector(".panel-title")?.textContent, "Sign in");
    assert.deepEqual(
      h.root.querySelectorAll("label.field-label").map((l) => l.textContent),
      ["Server", "Email", "Master password"],
    );
    const submit = button(h.root, "Sign In");
    assert.equal(submit.getAttribute("type"), "submit");
    assert.ok(submit.classList.contains("btn-primary"));
    assert.ok(submit.classList.contains("btn-block"));
  } finally {
    h.teardown();
  }
});

test("two-step view has one monospace code input, Cancel and a primary Continue", async () => {
  const h = mount(signedOut);
  try {
    await settle();
    await h.controller.signIn({
      baseUrl: "https://vault.example",
      email: "alice@example.com",
      masterPassword: "pw",
    });
    await settle();
    assert.equal(h.root.querySelectorAll("section.auth-card").length, 1);
    assert.equal(h.root.querySelector(".panel-title")?.textContent, "Two-step login");
    const code = h.root.querySelectorAll("#twofa-code");
    assert.equal(code.length, 1);
    assert.ok(code[0]?.classList.contains("input"));
    assert.ok(code[0]?.classList.contains("mono"));
    assert.equal(h.root.querySelectorAll("input.mono").length, 1);
    assert.equal(h.root.querySelectorAll("#twofa-remember").length, 1);
    assert.ok(!button(h.root, "Cancel").classList.contains("btn-primary"));
    const next = button(h.root, "Continue");
    assert.equal(next.getAttribute("type"), "submit");
    assert.ok(next.classList.contains("btn-primary"));
    assert.equal(h.root.querySelectorAll(".notice-error").length, 0);
  } finally {
    h.teardown();
  }
});

test("a two-step server error uses the error notice", async () => {
  const h = mount(signedOut, "Invalid code");
  try {
    await settle();
    await h.controller.signIn({
      baseUrl: "https://vault.example",
      email: "alice@example.com",
      masterPassword: "pw",
    });
    await settle();
    const notice = h.root.querySelector(".notice-error");
    assert.ok(notice);
    assert.equal(notice.textContent, "Invalid code");
  } finally {
    h.teardown();
  }
});
