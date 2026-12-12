import assert from "node:assert/strict";
import test from "node:test";
import { CEREMONY_ID_PARAM } from "../src/background/repromptVerification.ts";
import type { RuntimeResponseFor } from "../src/shared/messages.ts";
import {
  mountRepromptPage,
  type RepromptPageController,
  type RepromptSubmitRequest,
} from "../src/reprompt/index.ts";
import {
  MockDocument,
  MockElement,
  MockHTMLButtonElement,
  MockHTMLFormElement,
  MockHTMLInputElement,
  MockNode,
  installDomGlobals,
} from "./content/domShim.ts";

type SubmitResponse = RuntimeResponseFor<"vault:submitRepromptVerification">;

interface Deferred {
  promise: Promise<SubmitResponse>;
  resolve: (value: SubmitResponse) => void;
  reject: (error: unknown) => void;
}

function deferred(): Deferred {
  let resolve!: (value: SubmitResponse) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<SubmitResponse>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

interface Harness {
  doc: MockDocument;
  root: MockElement;
  controller: RepromptPageController;
  search: string;
  sent: RepromptSubmitRequest[];
  pending: Deferred[];
  closeCalls: number;
  teardown: () => void;
}

function mount(search: string): Harness {
  const restore = installDomGlobals();
  const g = globalThis as Record<string, unknown>;
  const prevDocument = g.document;
  const doc = new MockDocument();
  g.document = doc;
  const root = doc.createElement("main");
  root.id = "app";
  doc.body.appendChild(root);
  const harness = {
    doc,
    root,
    search,
    sent: [] as RepromptSubmitRequest[],
    pending: [] as Deferred[],
    closeCalls: 0,
  } as Harness;
  harness.controller = mountRepromptPage(root as unknown as HTMLElement, {
    search,
    send: (request) => {
      harness.sent.push(request);
      const next = deferred();
      harness.pending.push(next);
      return next.promise;
    },
    closeWindow: () => {
      harness.closeCalls += 1;
    },
  });
  harness.teardown = () => {
    g.document = prevDocument;
    restore();
  };
  return harness;
}

function field(h: Harness): MockHTMLInputElement {
  const found = h.root.querySelector("#reprompt-password");
  assert.ok(found instanceof MockHTMLInputElement);
  return found;
}

function form(h: Harness): MockHTMLFormElement {
  const found = h.root.querySelector("#reprompt-form");
  assert.ok(found instanceof MockHTMLFormElement);
  return found;
}

function button(h: Harness, id: string): MockHTMLButtonElement {
  const found = h.root.querySelector(`#${id}`);
  assert.ok(found instanceof MockHTMLButtonElement);
  return found;
}

function confirm(h: Harness): boolean {
  return form(h).dispatchEvent(
    new (globalThis as unknown as { Event: typeof Event }).Event("submit", {
      bubbles: true,
      cancelable: true,
    }) as unknown as Parameters<MockNode["dispatchEvent"]>[0],
  );
}

function typePassword(h: Harness, value: string): void {
  field(h).value = value;
}

function messageText(h: Harness): string {
  return h.root.querySelector("#reprompt-message")?.textContent ?? "";
}

function formDisabled(h: Harness): boolean {
  return field(h).disabled && button(h, "reprompt-confirm").disabled;
}

async function settle(): Promise<void> {
  for (let i = 0; i < 5; i += 1) {
    await Promise.resolve();
  }
}

function serializeDom(node: MockNode): string {
  const parts: string[] = [];
  const visit = (current: MockNode): void => {
    if (current instanceof MockElement) {
      parts.push(current.tagName);
      for (const name of ["id", "class", "type", "autocomplete", "value", "aria-live", "role"]) {
        const value = current.getAttribute(name);
        if (value !== null) {
          parts.push(`${name}=${value}`);
        }
      }
      if (current instanceof MockHTMLInputElement) {
        parts.push(`value:${current.value}`);
      }
    } else {
      parts.push(current.textContent);
    }
    for (const child of current.childNodes) {
      visit(child);
    }
  };
  visit(node);
  return parts.join("|");
}

test("reprompt page renders one password field with Confirm and Cancel", () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    const input = field(h);
    assert.equal(input.type, "password");
    assert.equal(input.autocomplete, "current-password");
    assert.equal(input.name, "");
    assert.equal(h.root.querySelectorAll("input").length, 1);
    assert.equal(button(h, "reprompt-confirm").type, "submit");
    assert.equal(button(h, "reprompt-cancel").type, "button");
    assert.equal(formDisabled(h), false);
  } finally {
    h.teardown();
  }
});

test("Confirm sends one submit with the URL's ceremony id and clears the field before the answer", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    typePassword(h, "correct horse");
    const notPrevented = confirm(h);
    assert.equal(notPrevented, false);
    assert.deepEqual(h.sent, [
      {
        type: "vault:submitRepromptVerification",
        ceremonyId: "ceremony-1",
        masterPassword: "correct horse",
      },
    ]);
    assert.equal(field(h).value, "");
    h.pending[0]?.resolve({ ok: true, result: { verified: true } });
    await settle();
    assert.equal(field(h).value, "");
    assert.equal(formDisabled(h), true);
    assert.equal(h.sent.length, 1);
    assert.equal(h.closeCalls, 0);
  } finally {
    h.teardown();
  }
});

test("authFailed shows the wrong-password message, keeps the form enabled and focuses the empty field", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    typePassword(h, "wrong");
    confirm(h);
    h.pending[0]?.resolve({
      ok: false,
      error: { code: "authFailed", message: "Invalid master password" },
    });
    await settle();
    assert.match(messageText(h), /wrong master password/i);
    assert.equal(formDisabled(h), false);
    assert.equal(field(h).value, "");
    assert.equal(h.doc.activeElement, field(h));

    typePassword(h, "right");
    confirm(h);
    assert.equal(h.sent.length, 2);
    assert.equal(h.sent[1]?.masterPassword, "right");
  } finally {
    h.teardown();
  }
});

for (const [label, answer] of [
  ["forbidden", { ok: false, error: { code: "forbidden", message: "gone" } }],
  ["invalidRequest", { ok: false, error: { code: "invalidRequest", message: "bad" } }],
  ["an undefined answer", undefined],
] as const) {
  test(`${label} shows that the request is no longer active and disables the form`, async () => {
    const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
    try {
      typePassword(h, "pw");
      confirm(h);
      h.pending[0]?.resolve(answer as unknown as SubmitResponse);
      await settle();
      assert.match(messageText(h), /no longer active/i);
      assert.equal(formDisabled(h), true);
      typePassword(h, "again");
      confirm(h);
      assert.equal(h.sent.length, 1);
    } finally {
      h.teardown();
    }
  });
}

test("a rejected send shows that the request is no longer active and disables the form", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    typePassword(h, "pw");
    confirm(h);
    h.pending[0]?.reject(new Error("Could not establish connection"));
    await settle();
    assert.match(messageText(h), /no longer active/i);
    assert.equal(formDisabled(h), true);
  } finally {
    h.teardown();
  }
});

test("Cancel closes the window and sends nothing", () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    typePassword(h, "typed but cancelled");
    button(h, "reprompt-cancel").click();
    assert.equal(h.closeCalls, 1);
    assert.equal(h.sent.length, 0);
    assert.equal(field(h).value, "");
    assert.equal(formDisabled(h), true);
  } finally {
    h.teardown();
  }
});

for (const search of ["", `?${CEREMONY_ID_PARAM}=`, "?other=1"]) {
  test(`a page without a ceremony id (${JSON.stringify(search)}) disables the form and sends nothing on Confirm`, () => {
    const h = mount(search);
    try {
      assert.equal(formDisabled(h), true);
      assert.match(messageText(h), /no longer active/i);
      typePassword(h, "pw");
      confirm(h);
      assert.equal(h.sent.length, 0);
      assert.equal(h.closeCalls, 0);
    } finally {
      h.teardown();
    }
  });
}

test("a second Confirm while one is in flight sends nothing", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    typePassword(h, "first");
    confirm(h);
    assert.equal(formDisabled(h), true);
    typePassword(h, "second");
    confirm(h);
    confirm(h);
    assert.equal(h.sent.length, 1);
    assert.equal(h.sent[0]?.masterPassword, "first");
    h.pending[0]?.resolve({ ok: true, result: { verified: true } });
    await settle();
    assert.equal(h.sent.length, 1);
  } finally {
    h.teardown();
  }
});

test("an empty field sends nothing on Confirm", () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
  try {
    confirm(h);
    assert.equal(h.sent.length, 0);
    assert.equal(formDisabled(h), false);
  } finally {
    h.teardown();
  }
});

for (const [label, settleWith] of [
  [
    "authFailed",
    (d: Deferred, pw: string) =>
      d.resolve({ ok: false, error: { code: "authFailed", message: `bad password ${pw}` } }),
  ],
  [
    "forbidden",
    (d: Deferred, pw: string) =>
      d.resolve({ ok: false, error: { code: "forbidden", message: `no ceremony for ${pw}` } }),
  ],
  ["a rejected send", (d: Deferred, pw: string) => d.reject(new Error(`failed with ${pw}`))],
] as const) {
  test(`after ${label} carrying the password, the password is nowhere on the page, in its state, storage, logs or URL`, async () => {
    const password = "hunter2-secret-master";
    const g = globalThis as Record<string, unknown>;
    const writes: unknown[] = [];
    const prevLocalStorage = g.localStorage;
    const prevSessionStorage = g.sessionStorage;
    const prevChrome = g.chrome;
    const recordingStorage = {
      setItem: (...args: unknown[]) => writes.push(args),
      getItem: () => null,
      removeItem: () => undefined,
      clear: () => undefined,
    };
    const recordingArea = {
      set: async (value: unknown) => {
        writes.push(value);
      },
      get: async () => ({}),
    };
    g.localStorage = recordingStorage;
    g.sessionStorage = recordingStorage;
    g.chrome = { storage: { local: recordingArea, session: recordingArea } };
    const logged: unknown[] = [];
    const consoleMethods = ["log", "info", "warn", "error", "debug"] as const;
    const prevConsole = consoleMethods.map((name) => console[name]);
    for (const name of consoleMethods) {
      console[name] = (...args: unknown[]) => {
        logged.push(args);
      };
    }
    const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-1`);
    try {
      typePassword(h, password);
      confirm(h);
      const d = h.pending[0];
      assert.ok(d);
      settleWith(d, password);
      await settle();
      assert.equal(h.sent.length, 1);
      assert.equal(h.doc.textContent.includes(password), false);
      assert.equal(serializeDom(h.doc).includes(password), false);
      assert.equal(JSON.stringify(h.controller.getState()).includes(password), false);
      assert.equal(h.search.includes(password), false);
      assert.equal(h.doc.location.href.includes(password), false);
      assert.equal(JSON.stringify(writes).includes(password), false);
      assert.equal(writes.length, 0);
      assert.equal(logged.length, 0);
      assert.equal(field(h).value, "");
    } finally {
      h.teardown();
      for (const [index, name] of consoleMethods.entries()) {
        console[name] = prevConsole[index] as (typeof console)[typeof name];
      }
      g.localStorage = prevLocalStorage;
      g.sessionStorage = prevSessionStorage;
      g.chrome = prevChrome;
    }
  });
}
