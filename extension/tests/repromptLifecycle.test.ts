import assert from "node:assert/strict";
import test from "node:test";
import { type RepromptLifecycleEvents, wireRepromptLifecycle } from "../src/background/repromptLifecycle.ts";

function fakeEvent<Args extends unknown[]>() {
  const listeners: Array<(...args: Args) => void> = [];
  return {
    listeners,
    addListener(listener: (...args: Args) => void) {
      listeners.push(listener);
    },
    fire(...args: Args) {
      for (const listener of listeners) {
        listener(...args);
      }
    },
  };
}

function fixture() {
  const calls: Array<[string, ...number[]]> = [];
  const gate = {
    frameNavigated(tabId: number, frameId: number) {
      calls.push(["frameNavigated", tabId, frameId]);
    },
    tabRemoved(tabId: number) {
      calls.push(["tabRemoved", tabId]);
    },
    windowClosed(windowId: number) {
      calls.push(["windowClosed", windowId]);
    },
  };
  const onCommitted = fakeEvent<[{ tabId: number; frameId: number; url: string }]>();
  const onTabRemoved = fakeEvent<[number, { windowId: number; isWindowClosing: boolean }]>();
  const onWindowRemoved = fakeEvent<[number]>();
  const events: RepromptLifecycleEvents = {
    webNavigation: { onCommitted },
    tabs: { onRemoved: onTabRemoved },
    windows: { onRemoved: onWindowRemoved },
  };
  wireRepromptLifecycle(gate, events);
  return { calls, onCommitted, onTabRemoved, onWindowRemoved };
}

test("a committed navigation reaches the gate with its tab and frame", () => {
  const ctx = fixture();
  assert.equal(ctx.onCommitted.listeners.length, 1);
  ctx.onCommitted.fire({ tabId: 5, frameId: 2, url: "https://example.test/" });
  ctx.onCommitted.fire({ tabId: 7, frameId: 0, url: "https://example.test/" });
  assert.deepEqual(ctx.calls, [
    ["frameNavigated", 5, 2],
    ["frameNavigated", 7, 0],
  ]);
});

test("a removed tab reaches the gate with its tab id", () => {
  const ctx = fixture();
  assert.equal(ctx.onTabRemoved.listeners.length, 1);
  ctx.onTabRemoved.fire(5, { windowId: 9, isWindowClosing: false });
  assert.deepEqual(ctx.calls, [["tabRemoved", 5]]);
});

test("a removed window reaches the gate with its window id", () => {
  const ctx = fixture();
  assert.equal(ctx.onWindowRemoved.listeners.length, 1);
  ctx.onWindowRemoved.fire(101);
  assert.deepEqual(ctx.calls, [["windowClosed", 101]]);
});
