import assert from "node:assert/strict";
import test from "node:test";
import {
  CEREMONY_ID_PARAM,
  REPROMPT_PAGE_PATH,
  RepromptVerificationGate,
  repromptPageUrl,
} from "../src/background/repromptVerification.ts";
import { VaultError } from "../src/shared/types.ts";

const RIGHT = "fake-right-master-password";
const WRONG = "fake-wrong-master-password";
const shown = { origin: "https://github.com", itemName: "GitHub" };

const flush = () => new Promise<void>((resolve) => setImmediate(resolve));

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

type Outcome = { state: "pending" } | { state: "resolved"; value: unknown } | { state: "rejected"; error: unknown };

function track(promise: Promise<unknown>) {
  const box: { outcome: Outcome } = { outcome: { state: "pending" } };
  promise.then(
    (value: unknown) => {
      box.outcome = { state: "resolved", value };
    },
    (error: unknown) => {
      box.outcome = { state: "rejected", error };
    },
  );
  return box;
}

function gateFixture(
  options: {
    verify?: (masterPassword: string) => Promise<void>;
    open?: (ceremonyId: string) => Promise<number>;
  } = {},
) {
  const opened: string[] = [];
  const closed: number[] = [];
  const verified: string[] = [];
  let nextWindow = 100;
  const gate = new RepromptVerificationGate({
    opener: {
      open:
        options.open ??
        (async (ceremonyId: string) => {
          opened.push(ceremonyId);
          nextWindow += 1;
          return nextWindow;
        }),
      async close(windowId: number) {
        closed.push(windowId);
      },
    },
    verify:
      options.verify ??
      (async (masterPassword: string) => {
        verified.push(masterPassword);
        if (masterPassword !== RIGHT) {
          throw new VaultError("authFailed", "Master password is incorrect");
        }
      }),
  });
  return { gate, opened, closed, verified };
}

async function submitError(promise: Promise<unknown>): Promise<VaultError> {
  try {
    await promise;
  } catch (error) {
    assert.ok(error instanceof VaultError, String(error));
    return error;
  }
  assert.fail("submit was expected to fail");
}

function assertRejectedWithReprompt(box: { outcome: Outcome }, label: string): void {
  assert.equal(box.outcome.state, "rejected", label);
  if (box.outcome.state === "rejected") {
    assert.ok(box.outcome.error instanceof VaultError, label);
    assert.equal((box.outcome.error as VaultError).code, "repromptRequired", label);
  }
}

test("the right password resolves the ceremony once and closes its window", async () => {
  const ctx = gateFixture();
  const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  assert.equal(ctx.opened.length, 1);
  const [ceremonyId] = ctx.opened;
  assert.ok(ceremonyId && ceremonyId.length >= 32);
  assert.deepEqual(await ctx.gate.submit(ceremonyId!, RIGHT), { verified: true });
  await flush();
  assert.equal(box.outcome.state, "resolved");
  assert.deepEqual(ctx.closed, [101]);
  const again = await submitError(ctx.gate.submit(ceremonyId!, RIGHT));
  assert.equal(again.code, "forbidden");
  assert.deepEqual(ctx.verified, [RIGHT]);
  assert.deepEqual(ctx.closed, [101]);
});

test("a wrong password answers authFailed, keeps the window, and a later right password resolves", async () => {
  const ctx = gateFixture();
  const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  const ceremonyId = ctx.opened[0]!;
  const wrong = await submitError(ctx.gate.submit(ceremonyId, WRONG));
  assert.equal(wrong.code, "authFailed");
  await flush();
  assert.equal(box.outcome.state, "pending");
  assert.deepEqual(ctx.closed, []);
  await ctx.gate.submit(ceremonyId, RIGHT);
  await flush();
  assert.equal(box.outcome.state, "resolved");
  assert.deepEqual(ctx.closed, [101]);
  assert.deepEqual(ctx.verified, [WRONG, RIGHT]);
});

test("a submit for an unknown or finished ceremony id is refused and calls no verify", async () => {
  const ctx = gateFixture();
  for (const id of ["", "unknown-ceremony", "__proto__"]) {
    const error = await submitError(ctx.gate.submit(id, RIGHT));
    assert.equal(error.code, "forbidden", id);
  }
  const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  const ceremonyId = ctx.opened[0]!;
  ctx.gate.locked();
  await flush();
  assertRejectedWithReprompt(box, "locked");
  const finished = await submitError(ctx.gate.submit(ceremonyId, RIGHT));
  assert.equal(finished.code, "forbidden");
  assert.deepEqual(ctx.verified, []);
});

test("a fresh gate after a service-worker restart refuses an old ceremony id without verifying", async () => {
  const before = gateFixture();
  track(before.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  const ceremonyId = before.opened[0]!;
  const after = gateFixture();
  const error = await submitError(after.gate.submit(ceremonyId, RIGHT));
  assert.equal(error.code, "forbidden");
  assert.deepEqual(after.verified, []);
});

test("window close, tab removal, lock and a superseding ceremony each reject with repromptRequired and close the window", async () => {
  const cancels: Array<[string, (ctx: ReturnType<typeof gateFixture>) => void]> = [
    ["window closed", (ctx) => ctx.gate.windowClosed(101)],
    ["tab removed", (ctx) => ctx.gate.tabRemoved(5)],
    ["locked", (ctx) => ctx.gate.locked()],
    [
      "superseded",
      (ctx) => {
        track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "other", ...shown }));
      },
    ],
  ];
  for (const [label, cancel] of cancels) {
    const ctx = gateFixture();
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
    await flush();
    const ceremonyId = ctx.opened[0]!;
    cancel(ctx);
    await flush();
    assertRejectedWithReprompt(box, label);
    assert.ok(ctx.closed.includes(101), label);
    const late = await submitError(ctx.gate.submit(ceremonyId, RIGHT));
    assert.equal(late.code, "forbidden", label);
    assert.deepEqual(ctx.verified, [], label);
  }
});

test("cancelling one ceremony leaves ceremonies of other tabs, frames and windows pending", async () => {
  const ctx = gateFixture();
  const a = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  const b = track(ctx.gate.request({ tabId: 5, frameId: 2, itemId: "guarded", ...shown }));
  const c = track(ctx.gate.request({ tabId: 6, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  ctx.gate.windowClosed(999);
  ctx.gate.tabRemoved(7);
  track(ctx.gate.request({ tabId: 6, frameId: 1, itemId: "guarded", ...shown }));
  await flush();
  assert.equal(a.outcome.state, "pending");
  assert.equal(b.outcome.state, "pending");
  assert.equal(c.outcome.state, "pending");
  ctx.gate.tabRemoved(5);
  await flush();
  assertRejectedWithReprompt(a, "tab 5 frame 0");
  assertRejectedWithReprompt(b, "tab 5 frame 2");
  assert.equal(c.outcome.state, "pending");
  await ctx.gate.submit(ctx.opened[2]!, RIGHT);
  await flush();
  assert.equal(c.outcome.state, "resolved");
});

test("one verification satisfies only the ceremony it was submitted for", async () => {
  const ctx = gateFixture();
  const a = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  const b = track(ctx.gate.request({ tabId: 6, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  await ctx.gate.submit(ctx.opened[1]!, RIGHT);
  await flush();
  assert.equal(a.outcome.state, "pending");
  assert.equal(b.outcome.state, "resolved");
  assert.deepEqual(ctx.closed, [102]);
});

test("a cancellation that lands while the password is being verified signs nothing", async () => {
  const cancels: Array<[string, (gate: RepromptVerificationGate) => void]> = [
    ["window closed", (gate) => gate.windowClosed(101)],
    ["tab removed", (gate) => gate.tabRemoved(5)],
    ["locked", (gate) => gate.locked()],
    [
      "superseded",
      (gate) => {
        track(gate.request({ tabId: 5, frameId: 0, itemId: "other", ...shown }));
      },
    ],
  ];
  for (const [label, cancel] of cancels) {
    const pending = deferred<void>();
    const ctx = gateFixture({ verify: () => pending.promise });
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
    await flush();
    const submitted = ctx.gate.submit(ctx.opened[0]!, RIGHT);
    await flush();
    cancel(ctx.gate);
    pending.resolve();
    const error = await submitError(submitted);
    assert.equal(error.code, "forbidden", label);
    await flush();
    assertRejectedWithReprompt(box, label);
  }
});

test("two concurrent right-password submits resolve the ceremony once", async () => {
  const pending = deferred<void>();
  let calls = 0;
  const ctx = gateFixture({
    verify: () => {
      calls += 1;
      return pending.promise;
    },
  });
  const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  const id = ctx.opened[0]!;
  const first = ctx.gate.submit(id, RIGHT);
  const second = ctx.gate.submit(id, RIGHT);
  pending.resolve();
  const results = await Promise.allSettled([first, second]);
  assert.equal(results.filter((result) => result.status === "fulfilled").length, 1);
  const refused = results.find((result) => result.status === "rejected");
  assert.ok(refused && refused.status === "rejected");
  assert.equal((refused.reason as VaultError).code, "forbidden");
  await flush();
  assert.equal(box.outcome.state, "resolved");
  assert.ok(calls <= 2);
  assert.deepEqual(ctx.closed, [101]);
});

test("an opener that fails rejects with repromptRequired, and a window that opens after a cancel is closed", async () => {
  const failing = gateFixture({
    open: async () => {
      throw new Error("no window");
    },
  });
  const failed = track(failing.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  assertRejectedWithReprompt(failed, "open failed");

  const throwing = gateFixture({
    open: () => {
      throw new Error("no window");
    },
  });
  const thrown = track(throwing.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  assertRejectedWithReprompt(thrown, "open threw");

  const slow = deferred<number>();
  const ids: string[] = [];
  const late = gateFixture({
    open: (ceremonyId) => {
      ids.push(ceremonyId);
      return slow.promise;
    },
  });
  const box = track(late.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  late.gate.locked();
  await flush();
  assertRejectedWithReprompt(box, "locked before open");
  slow.resolve(321);
  await flush();
  assert.deepEqual(late.closed, [321]);
  const error = await submitError(late.gate.submit(ids[0]!, RIGHT));
  assert.equal(error.code, "forbidden");
});

test("ceremony ids are unique per request", async () => {
  const ctx = gateFixture();
  for (let tabId = 0; tabId < 20; tabId += 1) {
    track(ctx.gate.request({ tabId, frameId: 0, itemId: "guarded", ...shown }));
  }
  await flush();
  assert.equal(new Set(ctx.opened).size, 20);
});

test("verify errors reach the submitter without the master password", async () => {
  const throwers: Array<[string, (masterPassword: string) => Promise<void>]> = [
    [
      "vault error",
      async (masterPassword) => {
        throw new VaultError("authFailed", `rejected ${masterPassword}`);
      },
    ],
    [
      "plain error",
      async (masterPassword) => {
        throw new Error(`boom ${masterPassword}`);
      },
    ],
    [
      "string",
      async (masterPassword) => {
        throw `boom ${masterPassword}`;
      },
    ],
  ];
  for (const [label, verify] of throwers) {
    const ctx = gateFixture({ verify });
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
    await flush();
    const error = await submitError(ctx.gate.submit(ctx.opened[0]!, WRONG));
    assert.equal(error.message.includes(WRONG), false, label);
    assert.equal(JSON.stringify(error.toPayload()).includes(WRONG), false, label);
    assert.equal(String(error.stack ?? "").includes(WRONG), false, label);
    assert.equal(box.outcome.state, "pending", label);
    assert.equal(ctx.opened.some((id) => id.includes(WRONG)), false, label);
  }
});

test("the reprompt page URL carries only the ceremony id", () => {
  const url = new URL(repromptPageUrl("chrome-extension://abc/", "ceremony-1"));
  assert.equal(url.pathname, `/${REPROMPT_PAGE_PATH}`);
  assert.deepEqual([...url.searchParams.keys()], [CEREMONY_ID_PARAM]);
  assert.equal(url.searchParams.get(CEREMONY_ID_PARAM), "ceremony-1");
});

test("a navigation of the calling frame cancels its ceremony, closes the window and no later event resurrects it", async () => {
  const ctx = gateFixture();
  const box = track(ctx.gate.request({ tabId: 5, frameId: 2, itemId: "guarded", ...shown }));
  await flush();
  const ceremonyId = ctx.opened[0]!;
  ctx.gate.frameNavigated(5, 2);
  await flush();
  assertRejectedWithReprompt(box, "frame navigated");
  assert.deepEqual(ctx.closed, [101]);
  const late = await submitError(ctx.gate.submit(ceremonyId, RIGHT));
  assert.equal(late.code, "forbidden");
  ctx.gate.frameNavigated(5, 2);
  ctx.gate.frameNavigated(5, 0);
  ctx.gate.tabRemoved(5);
  ctx.gate.windowClosed(101);
  await flush();
  assertRejectedWithReprompt(box, "after later events");
  const again = await submitError(ctx.gate.submit(ceremonyId, RIGHT));
  assert.equal(again.code, "forbidden");
  assert.deepEqual(ctx.verified, []);
  assert.deepEqual(ctx.closed, [101]);
});

test("a top-frame navigation cancels every ceremony of that tab, subframes included", async () => {
  const ctx = gateFixture();
  const top = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  const sub = track(ctx.gate.request({ tabId: 5, frameId: 3, itemId: "guarded", ...shown }));
  const other = track(ctx.gate.request({ tabId: 6, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  ctx.gate.frameNavigated(5, 0);
  await flush();
  assertRejectedWithReprompt(top, "top frame");
  assertRejectedWithReprompt(sub, "subframe");
  assert.equal(other.outcome.state, "pending");
  assert.deepEqual([...ctx.closed].sort(), [101, 102]);
  for (const id of ctx.opened.slice(0, 2)) {
    const error = await submitError(ctx.gate.submit(id, RIGHT));
    assert.equal(error.code, "forbidden");
  }
  assert.deepEqual(ctx.verified, []);
});

test("a navigation of another tab or of a sibling subframe leaves the ceremony pending", async () => {
  const ctx = gateFixture();
  const box = track(ctx.gate.request({ tabId: 5, frameId: 2, itemId: "guarded", ...shown }));
  await flush();
  ctx.gate.frameNavigated(5, 3);
  ctx.gate.frameNavigated(6, 2);
  ctx.gate.frameNavigated(6, 0);
  await flush();
  assert.equal(box.outcome.state, "pending");
  assert.deepEqual(ctx.closed, []);
  assert.deepEqual(await ctx.gate.submit(ctx.opened[0]!, RIGHT), { verified: true });
  await flush();
  assert.equal(box.outcome.state, "resolved");
  assert.deepEqual(ctx.closed, [101]);
});

test("a navigation that lands while the password is being verified signs nothing", async () => {
  for (const frameId of [2, 0]) {
    const pending = deferred<void>();
    const ctx = gateFixture({ verify: () => pending.promise });
    const box = track(ctx.gate.request({ tabId: 5, frameId: 2, itemId: "guarded", ...shown }));
    await flush();
    const submitted = ctx.gate.submit(ctx.opened[0]!, RIGHT);
    await flush();
    ctx.gate.frameNavigated(5, frameId);
    pending.resolve();
    const error = await submitError(submitted);
    assert.equal(error.code, "forbidden", `frame ${frameId}`);
    await flush();
    assertRejectedWithReprompt(box, `frame ${frameId}`);
  }
});

const isForbidden = (error: unknown) => error instanceof VaultError && error.code === "forbidden";

test("describe answers the origin and item name of each pending ceremony and nothing else", async () => {
  const ctx = gateFixture();
  track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  const example = { origin: "https://login.example.net", itemName: "Example" };
  track(ctx.gate.request({ tabId: 6, frameId: 3, itemId: "other", ...example }));
  await flush();
  const [first, second] = ctx.opened;
  assert.deepEqual(ctx.gate.describe(first!), shown);
  assert.deepEqual(ctx.gate.describe(second!), example);
  assert.deepEqual(ctx.verified, []);
});

test("describe is refused with forbidden for an unknown, resolved or cancelled ceremony", async () => {
  const ctx = gateFixture();
  for (const id of ["", "unknown-ceremony", "__proto__"]) {
    assert.throws(() => ctx.gate.describe(id), isForbidden, id);
  }
  const resolved = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  const resolvedId = ctx.opened[0]!;
  await ctx.gate.submit(resolvedId, RIGHT);
  await flush();
  assert.equal(resolved.outcome.state, "resolved");
  assert.throws(() => ctx.gate.describe(resolvedId), isForbidden);
  const cancels: Array<[string, () => void]> = [
    ["window closed", () => ctx.gate.windowClosed(102)],
    ["tab removed", () => ctx.gate.tabRemoved(5)],
    ["frame navigated", () => ctx.gate.frameNavigated(5, 0)],
    ["locked", () => ctx.gate.locked()],
  ];
  for (const [label, cancel] of cancels) {
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
    await flush();
    const ceremonyId = ctx.opened[ctx.opened.length - 1]!;
    assert.deepEqual(ctx.gate.describe(ceremonyId), shown, label);
    cancel();
    await flush();
    assertRejectedWithReprompt(box, label);
    assert.throws(() => ctx.gate.describe(ceremonyId), isForbidden, label);
  }
});

const OTHER = "fake-other-master-password";
const THIRD = "fake-third-master-password";

function ownVerifier(verify?: (masterPassword: string) => Promise<void>) {
  const calls: string[] = [];
  const verifier = async (masterPassword: string) => {
    calls.push(masterPassword);
    if (verify) {
      return verify(masterPassword);
    }
    if (masterPassword !== RIGHT) {
      throw new VaultError("authFailed", "Master password is incorrect");
    }
  };
  return { verifier, calls };
}

test("a ceremony with its own verifier checks the password only with it, and one without uses the gate's", async () => {
  const ctx = gateFixture();
  const own = ownVerifier();
  const first = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }, own.verifier));
  await flush();
  await submitError(ctx.gate.submit(ctx.opened[0]!, WRONG));
  assert.deepEqual(await ctx.gate.submit(ctx.opened[0]!, RIGHT), { verified: true });
  await flush();
  assert.deepEqual(first.outcome, { state: "resolved", value: RIGHT });
  assert.deepEqual(own.calls, [WRONG, RIGHT]);
  assert.deepEqual(ctx.verified, []);
  const second = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  await ctx.gate.submit(ctx.opened[1]!, RIGHT);
  await flush();
  assert.deepEqual(second.outcome, { state: "resolved", value: RIGHT });
  assert.deepEqual(ctx.verified, [RIGHT]);
  assert.deepEqual(own.calls, [WRONG, RIGHT]);
});

test("concurrent ceremonies each check their password with their own verifier only", async () => {
  const ctx = gateFixture();
  const accepting = (expected: string) =>
    ownVerifier(async (masterPassword) => {
      if (masterPassword !== expected) {
        throw new VaultError("authFailed", "Master password is incorrect");
      }
    });
  const a = accepting(OTHER);
  const b = accepting(THIRD);
  const boxA = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }, a.verifier));
  const boxB = track(ctx.gate.request({ tabId: 6, frameId: 0, itemId: "guarded", ...shown }, b.verifier));
  const boxC = track(ctx.gate.request({ tabId: 7, frameId: 0, itemId: "guarded", ...shown }));
  await flush();
  await submitError(ctx.gate.submit(ctx.opened[1]!, OTHER));
  await ctx.gate.submit(ctx.opened[1]!, THIRD);
  await ctx.gate.submit(ctx.opened[2]!, RIGHT);
  await flush();
  assert.equal(boxA.outcome.state, "pending");
  assert.deepEqual(boxB.outcome, { state: "resolved", value: THIRD });
  assert.deepEqual(boxC.outcome, { state: "resolved", value: RIGHT });
  await ctx.gate.submit(ctx.opened[0]!, OTHER);
  await flush();
  assert.deepEqual(boxA.outcome, { state: "resolved", value: OTHER });
  assert.deepEqual(a.calls, [OTHER]);
  assert.deepEqual(b.calls, [OTHER, THIRD]);
  assert.deepEqual(ctx.verified, [RIGHT]);
});

test("request resolves with the password its verifier accepted after a wrong one kept the window", async () => {
  for (const label of ["gate verifier", "own verifier"]) {
    const ctx = gateFixture();
    const own = ownVerifier();
    const target = { tabId: 5, frameId: 0, itemId: "guarded", ...shown };
    const box = track(label === "own verifier" ? ctx.gate.request(target, own.verifier) : ctx.gate.request(target));
    await flush();
    const ceremonyId = ctx.opened[0]!;
    const wrong = await submitError(ctx.gate.submit(ceremonyId, WRONG));
    assert.equal(wrong.code, "authFailed", label);
    await flush();
    assert.equal(box.outcome.state, "pending", label);
    assert.deepEqual(ctx.closed, [], label);
    await ctx.gate.submit(ceremonyId, RIGHT);
    await flush();
    assert.deepEqual(box.outcome, { state: "resolved", value: RIGHT }, label);
    assert.deepEqual(ctx.closed, [101], label);
  }
});

test("a cancellation that lands while a ceremony's own verifier is pending rejects it and the later success resolves nothing", async () => {
  const superseders: Array<{ outcome: Outcome }> = [];
  const cancels: Array<[string, (gate: RepromptVerificationGate) => void]> = [
    ["window closed", (gate) => gate.windowClosed(101)],
    ["tab removed", (gate) => gate.tabRemoved(5)],
    ["frame navigated", (gate) => gate.frameNavigated(5, 0)],
    ["locked", (gate) => gate.locked()],
    [
      "superseded",
      (gate) => {
        superseders.push(track(gate.request({ tabId: 5, frameId: 0, itemId: "other", ...shown })));
      },
    ],
  ];
  for (const [label, cancel] of cancels) {
    const pending = deferred<void>();
    const ctx = gateFixture();
    const own = ownVerifier(() => pending.promise);
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }, own.verifier));
    await flush();
    const submitted = ctx.gate.submit(ctx.opened[0]!, RIGHT);
    await flush();
    assert.deepEqual(own.calls, [RIGHT], label);
    cancel(ctx.gate);
    await flush();
    assertRejectedWithReprompt(box, label);
    pending.resolve();
    const error = await submitError(submitted);
    assert.equal(error.code, "forbidden", label);
    await flush();
    assertRejectedWithReprompt(box, label);
    assert.deepEqual(ctx.verified, [], label);
  }
  assert.equal(superseders.length, 1);
  assert.equal(superseders[0]!.outcome.state, "pending");
});

test("an own verifier's error reaches the submitter without the master password and keeps the ceremony pending", async () => {
  const throwers: Array<[string, (masterPassword: string) => Promise<void>]> = [
    [
      "vault error",
      async (masterPassword) => {
        throw new VaultError("authFailed", `rejected ${masterPassword}`);
      },
    ],
    [
      "plain error",
      async (masterPassword) => {
        throw new Error(`boom ${masterPassword}`);
      },
    ],
    [
      "string",
      async (masterPassword) => {
        throw `boom ${masterPassword}`;
      },
    ],
  ];
  for (const [label, verify] of throwers) {
    const ctx = gateFixture();
    const box = track(ctx.gate.request({ tabId: 5, frameId: 0, itemId: "guarded", ...shown }, verify));
    await flush();
    const error = await submitError(ctx.gate.submit(ctx.opened[0]!, WRONG));
    assert.equal(error.message.includes(WRONG), false, label);
    assert.equal(JSON.stringify(error.toPayload()).includes(WRONG), false, label);
    assert.equal(String(error.stack ?? "").includes(WRONG), false, label);
    assert.equal(box.outcome.state, "pending", label);
    assert.deepEqual(ctx.verified, [], label);
  }
});
