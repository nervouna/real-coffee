import assert from "node:assert/strict";
import test from "node:test";
import { createRepromptWindowOpener, type RepromptWindowCreateData } from "../src/background/repromptWindow.ts";

const BASE = "chrome-extension://extensionidextensionidextension/";

function fakeWindows(options: { created?: { id?: number } | undefined; createRejects?: boolean; removeRejects?: boolean } = {}) {
  const created: RepromptWindowCreateData[] = [];
  const removed: number[] = [];
  const windows = {
    async create(createData: RepromptWindowCreateData) {
      created.push(createData);
      if (options.createRejects) {
        throw new Error("Could not create window");
      }
      return "created" in options ? options.created : { id: 7 };
    },
    async remove(windowId: number) {
      removed.push(windowId);
      if (options.removeRejects) {
        throw new Error(`No window with id: ${windowId}.`);
      }
    },
  };
  const opener = createRepromptWindowOpener({ windows, getURL: (path) => `${BASE}${path}` });
  return { opener, created, removed };
}

test("open creates one focused popup window on reprompt.html with the ceremony id and resolves to its id", async () => {
  const ctx = fakeWindows();
  assert.equal(await ctx.opener.open("c-1"), 7);
  assert.deepEqual(ctx.created, [
    { url: `${BASE}reprompt.html?ceremony=c-1`, type: "popup", focused: true, width: 420, height: 360 },
  ]);
});

test("open percent-encodes the ceremony id and puts nothing else in the URL", async () => {
  const ctx = fakeWindows();
  await ctx.opener.open("a&b=c d");
  assert.equal(ctx.created.length, 1);
  const url = ctx.created[0]!.url;
  assert.equal(url, `${BASE}reprompt.html?ceremony=a%26b%3Dc+d`);
  const parsed = new URL(url);
  assert.deepEqual([...parsed.searchParams.keys()], ["ceremony"]);
  assert.equal(parsed.searchParams.get("ceremony"), "a&b=c d");
  assert.equal(parsed.hash, "");
});

test("open rejects when the created window has no numeric id or create rejects", async () => {
  for (const [label, options] of [
    ["no id", { created: {} }],
    ["undefined window", { created: undefined }],
    ["create rejects", { createRejects: true }],
  ] as const) {
    const ctx = fakeWindows(options);
    await assert.rejects(ctx.opener.open("c-1"), label);
    assert.equal(ctx.created.length, 1, label);
  }
});

test("close removes the window and resolves even when remove rejects", async () => {
  const ok = fakeWindows();
  await ok.opener.close(7);
  assert.deepEqual(ok.removed, [7]);
  const gone = fakeWindows({ removeRejects: true });
  await gone.opener.close(7);
  assert.deepEqual(gone.removed, [7]);
});
