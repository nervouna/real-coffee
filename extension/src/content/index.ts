import type {
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../shared/messages.ts";

export async function sendRuntimeMessage<K extends RuntimeRequest["type"]>(
  request: Extract<RuntimeRequest, { type: K }>,
): Promise<RuntimeResponseFor<K>> {
  return (await chrome.runtime.sendMessage(request)) as RuntimeResponseFor<K>;
}

async function copyTextInPage(text: string): Promise<boolean> {
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
      return false;
    }
  }
  return false;
}

if (typeof chrome !== "undefined" && chrome.runtime?.onMessage) {
  chrome.runtime.onMessage.addListener((message: unknown, _sender, sendResponse) => {
    if (!message || typeof message !== "object" || !("type" in message)) {
      return false;
    }
    const push = message as ContentScriptPushMessage;
    if (push.type === "content:copyToClipboard") {
      void copyTextInPage(push.text).then((ok) => {
        sendResponse({ ok });
      });
      return true;
    }
    if (push.type === "content:clearClipboard") {
      void copyTextInPage("").then((ok) => {
        sendResponse({ ok });
      });
      return true;
    }
    if (push.type === "content:quickFill" || push.type === "content:fillCredentials") {
      sendResponse({ ok: true });
      return false;
    }
    return false;
  });
}
