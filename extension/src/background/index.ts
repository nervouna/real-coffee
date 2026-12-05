import { NativeClient } from "../bridge/nativeClient.ts";
import type { ContentScriptPushMessage } from "../shared/messages.ts";
import { StandaloneVault } from "../vault/standaloneVault.ts";
import {
  SettingsStore,
  createDefaultLocalStorage,
  createDefaultSessionStorage,
} from "../vault/storage.ts";
import { WasmClient } from "../wasm/client.ts";
import { ClipboardService } from "./clipboard.ts";
import { VaultRouter } from "./vaultRouter.ts";

const localStorage = createDefaultLocalStorage();
const sessionStorage = createDefaultSessionStorage();
const settingsStore = new SettingsStore(localStorage);
const wasmClient = WasmClient.createDefault();
const nativeClient = new NativeClient();
const standaloneVault = new StandaloneVault({
  wasm: wasmClient,
  localStorage,
  sessionStorage,
});
const clipboard = new ClipboardService({ settingsStore });

const router = new VaultRouter({
  nativeClient,
  standaloneVault,
  wasmClient,
  settingsStore,
  clipboard,
});

if (typeof chrome !== "undefined" && chrome.runtime?.onMessage) {
  chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
    if (
      message &&
      typeof message === "object" &&
      "type" in message &&
      typeof (message as { type: unknown }).type === "string" &&
      (message as { type: string }).type.startsWith("offscreen:")
    ) {
      return false;
    }
    void router.handleRuntimeMessage(message).then(sendResponse);
    return true;
  });
}

if (typeof chrome !== "undefined" && chrome.alarms?.onAlarm) {
  chrome.alarms.onAlarm.addListener((alarm) => {
    void router.handleAlarm(alarm.name);
  });
}

if (typeof chrome !== "undefined" && chrome.commands?.onCommand) {
  chrome.commands.onCommand.addListener((command, tab) => {
    if (command !== "quick-fill") {
      return;
    }
    const push: ContentScriptPushMessage = { type: "content:quickFill" };
    if (tab?.id !== undefined) {
      void chrome.tabs.sendMessage(tab.id, push).catch(() => {});
      return;
    }
    void chrome.tabs
      .query({ active: true, currentWindow: true })
      .then((tabs) => {
        const activeId = tabs[0]?.id;
        if (activeId !== undefined) {
          return chrome.tabs.sendMessage(activeId, push);
        }
        return undefined;
      })
      .catch(() => {});
  });
}
