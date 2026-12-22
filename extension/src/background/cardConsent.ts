import type { CardPrompt, CardSuggestion } from "../shared/card.ts";

interface CardChoice {
  index: number;
  approved: ReadonlySet<string>;
}

async function currentChooser(windowId: number, sender: chrome.runtime.MessageSender, url: string): Promise<boolean> {
  const { tab, documentId } = sender;
  if (!documentId || tab?.windowId !== windowId || tab.id === undefined) {
    return false;
  }
  const [popup, contexts] = await Promise.all([
    chrome.windows.get(windowId, { populate: true }),
    chrome.runtime.getContexts({ documentIds: [documentId] }),
  ]);
  const active = popup.tabs?.length === 1 ? popup.tabs[0] : null;
  const context = contexts.length === 1 ? contexts[0] : null;
  return popup.type === "popup" && popup.focused && active?.id === tab.id && active.active &&
    active.url === url && !active.pendingUrl && context?.documentId === documentId &&
    context.documentUrl === url && context.frameId === 0 && context.tabId === tab.id && context.windowId === windowId;
}

export async function chooseCard(
  topOrigin: string,
  cards: CardSuggestion[],
  origins: ReadonlySet<string>,
  check: (index: number) => Promise<"ready" | "reprompt" | null>,
  signal: AbortSignal,
): Promise<CardChoice | "reprompt" | null> {
  if (signal.aborted) {
    return null;
  }
  const url = chrome.runtime.getURL("cardConsent.html?request=" + crypto.randomUUID());
  let windowId: number | undefined;
  let port: chrome.runtime.Port | null = null;
  let cancelled = false;
  let connect: (port: chrome.runtime.Port | null) => void;
  const ready = new Promise<chrome.runtime.Port | null>((resolve) => { connect = resolve; });
  let reply: ((answer: unknown) => void) | undefined;
  const cancel = () => {
    cancelled = true;
    connect(null);
    reply?.(null);
  };
  const closed = (id: number) => {
    if (id === windowId) {
      cancel();
    }
  };
  const connected = (candidate: chrome.runtime.Port) => {
    const { sender, name } = candidate;
    if (
      name !== "card-consent" || sender?.id !== chrome.runtime.id ||
      sender.origin !== chrome.runtime.getURL("").slice(0, -1) || sender.url !== url ||
      sender.frameId !== 0 || !sender.documentId || sender.documentLifecycle !== "active" || !sender.tab
    ) {
      return;
    }
    chrome.runtime.onConnect.removeListener(connected);
    candidate.onDisconnect.addListener(cancel);
    candidate.onMessage.addListener((answer: unknown) => {
      reply?.(answer);
      reply = undefined;
    });
    connect(candidate);
  };
  chrome.runtime.onConnect.addListener(connected);
  chrome.windows.onRemoved.addListener(closed);
  signal.addEventListener("abort", cancel);
  try {
    const created = await chrome.windows.create({ type: "popup", url, focused: true, width: 410, height: 500 });
    windowId = created?.id;
    if (windowId === undefined || cancelled) {
      return null;
    }
    port = await ready;
    const sender = port?.sender;
    if (!port || !sender || cancelled) {
      return null;
    }
    const ask = async (prompt: CardPrompt) => {
      if (!port || windowId === undefined || !await currentChooser(windowId, sender, url) || cancelled) {
        return null;
      }
      const response = new Promise<unknown>((resolve) => { reply = resolve; });
      port.postMessage(prompt);
      const answer = await response;
      if (answer === null || !await currentChooser(windowId, sender, url) || cancelled) {
        return null;
      }
      return answer;
    };
    const index = await ask({ topOrigin, cards });
    if (typeof index !== "number" || !Number.isSafeInteger(index) || !cards[index]) {
      return null;
    }
    if (cards[index].reprompt) {
      return "reprompt";
    }
    if (!origins.size) {
      return { index, approved: new Set() };
    }
    const state = await check(index);
    if (cancelled) {
      return null;
    }
    if (state !== "ready") {
      return state;
    }
    const approval = await ask({ topOrigin, origins: [...origins] });
    if (!Array.isArray(approval) || !approval.every((value) => typeof value === "string" && origins.has(value))) {
      return null;
    }
    return { index, approved: new Set(approval) };
  } finally {
    signal.removeEventListener("abort", cancel);
    chrome.runtime.onConnect.removeListener(connected);
    chrome.windows.onRemoved.removeListener(closed);
    port?.disconnect();
    if (windowId !== undefined) {
      await chrome.windows.remove(windowId).catch(() => {});
    }
  }
}
