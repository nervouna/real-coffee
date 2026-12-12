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
type DescribeResponse = RuntimeResponseFor<"vault:describeRepromptCeremony">;
type DescribeRequest = { type: "vault:describeRepromptCeremony"; ceremonyId: string };

interface DescribeDeferred {
  promise: Promise<DescribeResponse>;
  resolve: (value: DescribeResponse) => void;
  reject: (error: unknown) => void;
}

function describeDeferred(): DescribeDeferred {
  let resolve!: (value: DescribeResponse) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<DescribeResponse>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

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
  described: DescribeRequest[];
  describing: DescribeDeferred[];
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
    described: [] as DescribeRequest[],
    describing: [] as DescribeDeferred[],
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
    describe: (request) => {
      harness.described.push(request);
      const next = describeDeferred();
      harness.describing.push(next);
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

const DESCRIPTION = { origin: "https://example.com", itemName: "Example login" };

async function mountReady(search: string): Promise<Harness> {
  const h = mount(search);
  const d = h.describing[0];
  assert.ok(d);
  d.resolve({ ok: true, result: DESCRIPTION });
  await settle();
  return h;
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

test("reprompt page renders one password field with Confirm and Cancel", async () => {
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
    const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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

test("Cancel closes the window and sends nothing", async () => {
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
      assert.equal(h.described.length, 0);
      assert.equal(h.closeCalls, 0);
    } finally {
      h.teardown();
    }
  });
}

test("a second Confirm while one is in flight sends nothing", async () => {
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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

test("an empty field sends nothing on Confirm", async () => {
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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
    const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-1`);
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

function cancelEnabled(h: Harness): boolean {
  return !button(h, "reprompt-cancel").disabled;
}

function ddText(h: Harness, id: string): string {
  return h.root.querySelector(`#${id}`)?.textContent ?? "";
}

test("with a ceremony id the page loads with the field and Confirm disabled, Cancel enabled, and one describe for that ceremony", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    assert.equal(h.controller.getState().phase, "loading");
    assert.equal(field(h).disabled, true);
    assert.equal(button(h, "reprompt-confirm").disabled, true);
    assert.equal(cancelEnabled(h), true);
    assert.notEqual(h.doc.activeElement, field(h));
    assert.deepEqual(h.described, [
      { type: "vault:describeRepromptCeremony", ceremonyId: "ceremony-7" },
    ]);
    typePassword(h, "too early");
    confirm(h);
    assert.equal(h.sent.length, 0);
    await settle();
    assert.equal(field(h).disabled, true);
    assert.equal(h.described.length, 1);
  } finally {
    h.teardown();
  }
});

test("a valid description shows the site and item, enters ready and focuses the field", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    h.describing[0]?.resolve({
      ok: true,
      result: { origin: "https://accounts.example.org", itemName: "Work account" },
    });
    await settle();
    assert.equal(ddText(h, "reprompt-origin"), "https://accounts.example.org");
    assert.equal(ddText(h, "reprompt-item"), "Work account");
    assert.equal(h.controller.getState().phase, "ready");
    assert.equal(formDisabled(h), false);
    assert.equal(h.doc.activeElement, field(h));
    assert.equal(h.described.length, 1);
  } finally {
    h.teardown();
  }
});

test("the description is a dl before the password label with Site and Item terms", async () => {
  const h = await mountReady(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    const description = h.root.querySelector("#reprompt-description");
    assert.ok(description);
    assert.equal(description.tagName, "DL");
    assert.deepEqual(
      description.children.map((child) => [child.tagName, child.id, child.textContent]),
      [
        ["DT", "", "Site"],
        ["DD", "reprompt-origin", DESCRIPTION.origin],
        ["DT", "", "Item"],
        ["DD", "reprompt-item", DESCRIPTION.itemName],
      ],
    );
    const formChildren = form(h).children;
    const descriptionIndex = formChildren.indexOf(description);
    const labelIndex = formChildren.findIndex((child) => child.tagName === "LABEL");
    assert.ok(descriptionIndex >= 0);
    assert.ok(descriptionIndex < labelIndex);
  } finally {
    h.teardown();
  }
});

for (const [label, settleWith] of [
  ["a rejected describe", (d: DescribeDeferred) => d.reject(new Error("no receiver"))],
  [
    "forbidden",
    (d: DescribeDeferred) =>
      d.resolve({ ok: false, error: { code: "forbidden" } } as unknown as DescribeResponse),
  ],
  [
    "a missing origin",
    (d: DescribeDeferred) =>
      d.resolve({ ok: true, result: { itemName: "Item" } } as unknown as DescribeResponse),
  ],
  [
    "an empty origin",
    (d: DescribeDeferred) => d.resolve({ ok: true, result: { origin: "", itemName: "Item" } }),
  ],
  [
    "a missing itemName",
    (d: DescribeDeferred) =>
      d.resolve({
        ok: true,
        result: { origin: "https://example.com" },
      } as unknown as DescribeResponse),
  ],
  [
    "an empty itemName",
    (d: DescribeDeferred) =>
      d.resolve({ ok: true, result: { origin: "https://example.com", itemName: "" } }),
  ],
  [
    "a non-string itemName",
    (d: DescribeDeferred) =>
      d.resolve({
        ok: true,
        result: { origin: "https://example.com", itemName: 7 },
      } as unknown as DescribeResponse),
  ],
  [
    "an undefined answer",
    (d: DescribeDeferred) => d.resolve(undefined as unknown as DescribeResponse),
  ],
] as const) {
  test(`describe answered with ${label} ends inactive with the field disabled`, async () => {
    const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
    try {
      const d = h.describing[0];
      assert.ok(d);
      settleWith(d);
      await settle();
      assert.equal(h.controller.getState().phase, "inactive");
      assert.equal(
        messageText(h),
        "This request is no longer active. You can close this window.",
      );
      assert.equal(formDisabled(h), true);
      assert.notEqual(h.doc.activeElement, field(h));
      typePassword(h, "pw");
      confirm(h);
      assert.equal(h.sent.length, 0);
    } finally {
      h.teardown();
    }
  });
}

test("markup in the origin and item name shows as literal text and adds no element", async () => {
  const markup = "<img src=x onerror=alert(1)>";
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    h.describing[0]?.resolve({
      ok: true,
      result: { origin: `https://x.test/${markup}`, itemName: markup },
    });
    await settle();
    for (const [id, expected] of [
      ["reprompt-origin", `https://x.test/${markup}`],
      ["reprompt-item", markup],
    ] as const) {
      const dd = h.root.querySelector(`#${id}`);
      assert.ok(dd);
      assert.equal(dd.textContent, expected);
      assert.equal(dd.children.length, 0);
    }
    assert.equal(h.root.querySelectorAll("img").length, 0);
  } finally {
    h.teardown();
  }
});

test("Cancel while the describe is pending closes the window and a later answer leaves it cancelled", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    const d = h.describing[0];
    assert.ok(d);
    assert.equal(h.controller.getState().phase, "loading");
    button(h, "reprompt-cancel").click();
    assert.equal(h.closeCalls, 1);
    assert.equal(h.controller.getState().phase, "cancelled");
    d.resolve({ ok: true, result: DESCRIPTION });
    await settle();
    assert.equal(h.controller.getState().phase, "cancelled");
    assert.equal(formDisabled(h), true);
    assert.equal(ddText(h, "reprompt-origin"), "");
    assert.equal(ddText(h, "reprompt-item"), "");
    assert.notEqual(h.doc.activeElement, field(h));
    assert.equal(h.sent.length, 0);
  } finally {
    h.teardown();
  }
});

test("a failed describe answered after Cancel leaves the page cancelled", async () => {
  const h = mount(`?${CEREMONY_ID_PARAM}=ceremony-7`);
  try {
    const d = h.describing[0];
    assert.ok(d);
    assert.equal(h.controller.getState().phase, "loading");
    button(h, "reprompt-cancel").click();
    d.reject(new Error("late"));
    await settle();
    assert.equal(h.controller.getState().phase, "cancelled");
    assert.equal(messageText(h), "");
  } finally {
    h.teardown();
  }
});
