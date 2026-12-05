import type { OffscreenMessage } from "../shared/messages.ts";

async function writeClipboardText(text: string): Promise<boolean> {
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    try {
      await navigator.clipboard.writeText(text);
      return true;
    } catch {
    }
  }

  if (typeof document !== "undefined") {
    const textarea = document.createElement("textarea");
    textarea.value = text;
    textarea.setAttribute("readonly", "");
    textarea.style.position = "fixed";
    textarea.style.opacity = "0";
    document.body.appendChild(textarea);
    textarea.focus();
    textarea.select();
    try {
      return document.execCommand("copy");
    } catch {
      return false;
    } finally {
      textarea.remove();
    }
  }

  return false;
}

if (typeof chrome !== "undefined" && chrome.runtime?.onMessage) {
  chrome.runtime.onMessage.addListener((message: unknown, _sender, sendResponse) => {
    if (!message || typeof message !== "object" || !("type" in message)) {
      return false;
    }
    const typed = message as OffscreenMessage;
    if (typed.type === "offscreen:copyToClipboard") {
      void writeClipboardText(typed.text).then((ok) => {
        sendResponse({ ok });
      });
      return true;
    }
    if (typed.type === "offscreen:clearClipboard") {
      void writeClipboardText("").then((ok) => {
        sendResponse({ ok });
      });
      return true;
    }
    return false;
  });
}
