import type {
  ContentFillAnswer,
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../shared/messages.ts";
import { getTabFrames } from "../shared/frames.ts";
import type { ActiveTabInfo, PopupEnvironment, PopupPreferences } from "./types.ts";

const PREFERENCES_KEY = "rc.popup.preferences";

export function createChromePopupEnvironment(): PopupEnvironment {
  return {
    async sendRuntimeMessage<K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> {
      return (await chrome.runtime.sendMessage(request)) as RuntimeResponseFor<K>;
    },

    async getActiveTab(): Promise<ActiveTabInfo> {
      if (typeof chrome === "undefined" || !chrome.tabs?.query) {
        return { id: null, url: null, title: null };
      }
      try {
        const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
        const tab = tabs[0];
        return {
          id: tab?.id ?? null,
          url: tab?.url ?? null,
          title: tab?.title ?? null,
        };
      } catch {
        return { id: null, url: null, title: null };
      }
    },

    getTabFrames,

    watchCardPage(page, invalidate) {
      const events = [
        chrome.webNavigation.onBeforeNavigate,
        chrome.webNavigation.onCommitted,
        chrome.webNavigation.onHistoryStateUpdated,
        chrome.webNavigation.onReferenceFragmentUpdated,
      ];
      const onNavigation = ({ tabId, frameId }: chrome.webNavigation.WebNavigationBaseCallbackDetails) => {
        if (tabId === page.tabId && page.frames.some((frame) => frame.frameId === frameId)) {
          invalidate();
        }
      };
      for (const event of events) {
        event.addListener(onNavigation);
      }
      chrome.tabs.onActivated?.addListener(invalidate);
      globalThis.window?.addEventListener("pagehide", invalidate);
      return () => {
        for (const event of events) {
          event.removeListener(onNavigation);
        }
        chrome.tabs.onActivated?.removeListener(invalidate);
        globalThis.window?.removeEventListener("pagehide", invalidate);
      };
    },

    async sendCardMessage(tabId, frameId, documentId, message) {
      return chrome.tabs.sendMessage(tabId, message, { frameId, documentId });
    },

    async sendTabMessage(
      tabId: number,
      message: ContentScriptPushMessage,
      frameId: number,
    ): Promise<ContentFillAnswer | null> {
      const answer: unknown = await chrome.tabs.sendMessage(tabId, message, { frameId });
      if (
        answer !== null &&
        typeof answer === "object" &&
        "filled" in answer &&
        typeof answer.filled === "boolean"
      ) {
        return { ok: "ok" in answer && answer.ok === true, filled: answer.filled };
      }
      return null;
    },

    async loadPreferences(): Promise<PopupPreferences> {
      if (typeof chrome === "undefined" || !chrome.storage?.local) {
        return { autoCopyTotp: false };
      }
      try {
        const stored = await chrome.storage.local.get(PREFERENCES_KEY);
        const raw = stored[PREFERENCES_KEY] as Partial<PopupPreferences> | undefined;
        return {
          autoCopyTotp: Boolean(raw?.autoCopyTotp),
        };
      } catch {
        return { autoCopyTotp: false };
      }
    },

    async savePreferences(prefs: PopupPreferences): Promise<void> {
      if (typeof chrome === "undefined" || !chrome.storage?.local) {
        return;
      }
      await chrome.storage.local.set({ [PREFERENCES_KEY]: prefs });
    },

    getExtensionId(): string {
      if (typeof chrome === "undefined" || !chrome.runtime?.id) {
        return "";
      }
      return chrome.runtime.id;
    },

    nowMs(): number {
      return Date.now();
    },
  };
}
