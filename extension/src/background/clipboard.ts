import { safeErrorMessage } from "../shared/redact.ts";
import { VaultError } from "../shared/types.ts";
import type { OffscreenMessage } from "../shared/messages.ts";
import { SettingsStore } from "../vault/storage.ts";

export const CLIPBOARD_CLEAR_ALARM = "rc.clipboard-clear";

export interface AlarmsLike {
  create(name: string, alarmInfo: { delayInMinutes?: number; when?: number }): Promise<void> | void;
  clear(name: string): Promise<boolean> | boolean;
}

export interface ClipboardFrameTarget {
  tabId: number;
  frameIds: number[];
}

export interface ClipboardServiceOptions {
  alarms?: AlarmsLike;
  settingsStore?: SettingsStore;
  writeClipboard?: (text: string, target?: ClipboardFrameTarget) => Promise<void>;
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

async function sendToFrames(message: object, target: ClipboardFrameTarget | undefined): Promise<boolean> {
  if (!target || typeof chrome === "undefined" || !chrome.tabs?.sendMessage) {
    return false;
  }
  for (const frameId of target.frameIds) {
    try {
      await chrome.tabs.sendMessage(target.tabId, message, { frameId });
      return true;
    } catch {
    }
  }
  return false;
}

async function activeTopFrameTarget(): Promise<ClipboardFrameTarget | undefined> {
  if (typeof chrome === "undefined" || !chrome.tabs?.query) {
    return undefined;
  }
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    const tabId = tabs[0]?.id;
    return tabId === undefined ? undefined : { tabId, frameIds: [0] };
  } catch {
    return undefined;
  }
}

async function defaultWriteClipboard(text: string, target?: ClipboardFrameTarget): Promise<void> {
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
  const tabSent = await sendToFrames({ type: "content:copyToClipboard", text }, target);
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
  const tabSent = await sendToFrames(
    { type: "content:clearClipboard" },
    await activeTopFrameTarget(),
  );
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
  private readonly writeFn: (text: string, target?: ClipboardFrameTarget) => Promise<void>;
  private readonly clearFn: () => Promise<void>;

  constructor(options: ClipboardServiceOptions = {}) {
    this.alarms = options.alarms ?? defaultAlarms();
    this.settingsStore = options.settingsStore ?? new SettingsStore();
    this.writeFn = options.writeClipboard ?? defaultWriteClipboard;
    this.clearFn = options.clearClipboard ?? defaultClearClipboard;
  }

  async copy(
    text: string,
    options: {
      clearAfterSeconds?: number;
      isSensitive?: boolean;
      target?: ClipboardFrameTarget;
    } = {},
  ): Promise<{ copied: true; clearScheduled: boolean }> {
    try {
      await this.writeFn(text, options.target);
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
