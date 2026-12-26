import type { CardMessage, InlineCardMessage } from "../shared/card.ts";
import { handleCardMessage } from "./cardFill.ts";
import type {
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../shared/messages.ts";
import { ContentController } from "./controller.ts";
import { PasskeyPrompt } from "./passkeyPrompt.ts";
import { WebAuthnBridge } from "./webauthnBridge.ts";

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

const passkeyPrompt = typeof document !== "undefined" ? new PasskeyPrompt(document) : null;

const webauthnBridge =
  typeof window !== "undefined" && typeof document !== "undefined" && passkeyPrompt
    ? new WebAuthnBridge({
        win: window,
        doc: document,
        prompt: passkeyPrompt,
        sendRuntimeMessage,
      })
    : null;

if (webauthnBridge) {
  webauthnBridge.attach();
}

const controller =
  typeof document !== "undefined"
    ? new ContentController({
        doc: document,
        win: typeof window !== "undefined" ? window : null,
        sendRuntimeMessage,
      })
    : null;

if (controller) {
  if (document.readyState === "loading") {
    document.addEventListener(
      "DOMContentLoaded",
      () => {
        void controller.start();
      },
      { once: true },
    );
  } else {
    void controller.start();
  }
}

if (typeof chrome !== "undefined" && chrome.runtime?.onMessage) {
  const page = typeof document === "undefined" ? null : document;
  chrome.runtime.onMessage.addListener((message: unknown, sender, sendResponse) => {
    if (!message || typeof message !== "object" || !("type" in message)) {
      return false;
    }
    const inline = message.type === "content:inlineCardFields" || message.type === "content:inlineCard";
    if (inline || message.type === "content:cardFields" || message.type === "content:fillCard") {
      const source = inline ? "background.js" : "popup.html";
      if (!page || sender.tab || sender.id !== chrome.runtime.id || sender.url !== chrome.runtime.getURL(source)) {
        return false;
      }
      void handleCardMessage(page, message as CardMessage | InlineCardMessage, sendRuntimeMessage)
        .then(sendResponse)
        .catch(() => sendResponse(null));
      return true;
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
      if (!controller) {
        sendResponse(
          push.type === "content:fillCredentials" ? { ok: false, filled: false } : { ok: false },
        );
        return false;
      }
      void controller
        .handlePushMessage(push)
        .then((filled) => {
          sendResponse(
            push.type === "content:fillCredentials" ? { ok: true, filled } : { ok: true },
          );
        })
        .catch(() => {
          sendResponse(
            push.type === "content:fillCredentials"
              ? { ok: false, filled: false }
              : { ok: false },
          );
        });
      return true;
    }
    return false;
  });
}
