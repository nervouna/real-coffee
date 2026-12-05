import { safeErrorMessage } from "../shared/redact.ts";
import { VaultError } from "../shared/types.ts";
import type { OffscreenMessage } from "../shared/messages.ts";
import { SettingsStore } from "../vault/storage.ts";

export const CLIPBOARD_CLEAR_ALARM = "rc.clipboard-clear";

export interface AlarmsLike {
  create(name: string, alarmInfo: { delayInMinutes?: number; when?: number }): Promise<void> | void;
  clear(name: string): Promise<boolean> | boolean;
}

export interface ClipboardServiceOptions {
  alarms?: AlarmsLike;
  settingsStore?: SettingsStore;
  writeClipboard?: (text: string) => Promise<void>;
  clearClipboard?: () => Promise<void>;
}

async function ensureOffscreenDocument(): Promise<boolean> {
  if (typeof chrome === "undefined" || !chrome.offscreen?.createDocument) {
    return false;
  }
  try {
    if (typeof chrome.runtime?.getContexts === "function") {
      const contexts = await chrome.runtime.getContexts({
        contextTypes: ["OFFSCREEN_DOCUMENT" as chrome.runtime.ContextType],
      });
      if (contexts.length > 0) {
        return true;
      }
    }
    await chrome.offscreen.createDocument({
      url: "offscreen.html",
      reasons: ["CLIPBOARD"],
      justification: "Copy credential to clipboard and clear after timeout",
    });
    return true;
  } catch (error) {
    const msg = safeErrorMessage(error).toLowerCase();
    if (msg.includes("single offscreen document")) {
      return true;
    }
    return false;
  }
}

async function sendToActiveTab(message: object): Promise<boolean> {
  if (typeof chrome === "undefined" || !chrome.tabs?.query || !chrome.tabs?.sendMessage) {
    return false;
  }
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    const tabId = tabs[0]?.id;
    if (tabId === undefined) {
      return false;
    }
    await chrome.tabs.sendMessage(tabId, message);
    return true;
  } catch {
    return false;
  }
}

async function defaultWriteClipboard(text: string): Promise<void> {
  const hasOffscreen = await ensureOffscreenDocument();
  if (hasOffscreen && typeof chrome !== "undefined" && chrome.runtime?.sendMessage) {
    const msg: OffscreenMessage = { type: "offscreen:copyToClipboard", text };
    try {
      const res = (await chrome.runtime.sendMessage(msg)) as { ok?: boolean } | undefined;
      if (res?.ok) {
        return;
      }
    } catch {
    }
  }
  const tabSent = await sendToActiveTab({ type: "content:copyToClipboard", text });
  if (tabSent) {
    return;
  }
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    await navigator.clipboard.writeText(text);
    return;
  }
  throw new VaultError("unsupported", "Clipboard write is unavailable in this context");
}

async function defaultClearClipboard(): Promise<void> {
  const hasOffscreen = await ensureOffscreenDocument();
  if (hasOffscreen && typeof chrome !== "undefined" && chrome.runtime?.sendMessage) {
    const msg: OffscreenMessage = { type: "offscreen:clearClipboard" };
    try {
      const res = (await chrome.runtime.sendMessage(msg)) as { ok?: boolean } | undefined;
      if (res?.ok) {
        return;
      }
    } catch {
    }
  }
  const tabSent = await sendToActiveTab({ type: "content:clearClipboard" });
  if (tabSent) {
    return;
  }
  if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
    await navigator.clipboard.writeText("");
  }
}

function defaultAlarms(): AlarmsLike | undefined {
  if (typeof chrome !== "undefined" && chrome.alarms) {
    return chrome.alarms as unknown as AlarmsLike;
  }
  return undefined;
}

export class ClipboardService {
  private readonly alarms: AlarmsLike | undefined;
  private readonly settingsStore: SettingsStore;
  private readonly writeFn: (text: string) => Promise<void>;
  private readonly clearFn: () => Promise<void>;

  constructor(options: ClipboardServiceOptions = {}) {
    this.alarms = options.alarms ?? defaultAlarms();
    this.settingsStore = options.settingsStore ?? new SettingsStore();
    this.writeFn = options.writeClipboard ?? defaultWriteClipboard;
    this.clearFn = options.clearClipboard ?? defaultClearClipboard;
  }

  async copy(
    text: string,
    options: { clearAfterSeconds?: number; isSensitive?: boolean } = {},
  ): Promise<{ copied: true; clearScheduled: boolean }> {
    try {
      await this.writeFn(text);
    } catch (error) {
      if (error instanceof VaultError) {
        throw error;
      }
      throw new VaultError("internalError", safeErrorMessage(error, [text]), [text]);
    }

    const isSensitive = options.isSensitive ?? true;
    if (!isSensitive) {
      return { copied: true, clearScheduled: false };
    }

    const settings = await this.settingsStore.load();
    const delaySeconds = options.clearAfterSeconds ?? settings.clipboardClearSeconds;
    if (delaySeconds > 0 && this.alarms) {
      await this.alarms.create(CLIPBOARD_CLEAR_ALARM, {
        delayInMinutes: delaySeconds / 60,
      });
      return { copied: true, clearScheduled: true };
    }

    return { copied: true, clearScheduled: false };
  }

  async clear(): Promise<{ cleared: boolean }> {
    try {
      await this.clearFn();
      await this.alarms?.clear(CLIPBOARD_CLEAR_ALARM);
      return { cleared: true };
    } catch {
      return { cleared: false };
    }
  }
}
