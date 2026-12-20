export async function confirmCardOrigins(
  topOrigin: string,
  origins: ReadonlySet<string>,
  signal: AbortSignal,
): Promise<ReadonlySet<string> | null> {
  if (signal.aborted) {
    return null;
  }
  const url = chrome.runtime.getURL("cardConsent.html?request=" + crypto.randomUUID());
  let windowId: number | undefined;
  let port: chrome.runtime.Port | undefined;
  let respond: (approved: ReadonlySet<string> | null) => void;
  const choice = new Promise<ReadonlySet<string> | null>((resolve) => { respond = resolve; });
  const cancel = () => respond(null);
  const closed = (id: number) => {
    if (id === windowId) {
      cancel();
    }
  };
  const present = () => {
    if (!port || windowId === undefined) {
      return;
    }
    if (port.sender?.tab?.windowId !== windowId || signal.aborted) {
      cancel();
      return;
    }
    port.onMessage.addListener((answer: unknown) => {
      if (!Array.isArray(answer) || !answer.every((origin) => typeof origin === "string" && origins.has(origin))) {
        cancel();
        return;
      }
      respond(new Set(answer));
    });
    port.postMessage({ topOrigin, origins: [...origins] });
  };
  const connected = (candidate: chrome.runtime.Port) => {
    const { sender, name } = candidate;
    if (
      port || name !== "card-consent" || sender?.id !== chrome.runtime.id ||
      sender.url !== url || sender.frameId !== 0 || !sender.tab
    ) {
      return;
    }
    port = candidate;
    port.onDisconnect.addListener(cancel);
    present();
  };
  chrome.runtime.onConnect.addListener(connected);
  chrome.windows.onRemoved.addListener(closed);
  signal.addEventListener("abort", cancel);
  try {
    const created = await chrome.windows.create({ type: "popup", url, focused: true, width: 410, height: 460 });
    windowId = created?.id;
    if (windowId === undefined || signal.aborted) {
      return null;
    }
    present();
    return await choice;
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
