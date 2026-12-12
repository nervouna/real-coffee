import type { RepromptVerificationGate } from "./repromptVerification.ts";

interface LifecycleEvent<Listener> {
  addListener(listener: Listener): void;
}

export interface RepromptLifecycleEvents {
  webNavigation: {
    onCommitted: LifecycleEvent<(details: { tabId: number; frameId: number }) => void>;
  };
  tabs: { onRemoved: LifecycleEvent<(tabId: number) => void> };
  windows: { onRemoved: LifecycleEvent<(windowId: number) => void> };
}

export type RepromptLifecycleGate = Pick<RepromptVerificationGate, "frameNavigated" | "tabRemoved" | "windowClosed">;

export function wireRepromptLifecycle(gate: RepromptLifecycleGate, events: RepromptLifecycleEvents): void {
  events.webNavigation.onCommitted.addListener((details) => gate.frameNavigated(details.tabId, details.frameId));
  events.tabs.onRemoved.addListener((tabId) => gate.tabRemoved(tabId));
  events.windows.onRemoved.addListener((windowId) => gate.windowClosed(windowId));
}
