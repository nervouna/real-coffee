import { NativeClient } from "../bridge/nativeClient.ts";
import { StandaloneVault } from "../vault/standaloneVault.ts";
import {
  SettingsStore,
  createDefaultLocalStorage,
  createDefaultSessionStorage,
} from "../vault/storage.ts";
import { WasmClient } from "../wasm/client.ts";
import { ClipboardService } from "./clipboard.ts";
import { wireRepromptLifecycle } from "./repromptLifecycle.ts";
import { createRepromptWindowOpener } from "./repromptWindow.ts";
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

const repromptWindowsAvailable =
  typeof chrome !== "undefined" &&
  typeof chrome.runtime?.getURL === "function" &&
  Boolean(chrome.windows?.onRemoved && chrome.tabs?.onRemoved && chrome.webNavigation?.onCommitted);

const router = new VaultRouter({
  nativeClient,
  standaloneVault,
  wasmClient,
  settingsStore,
  clipboard,
  repromptOpener: repromptWindowsAvailable
    ? createRepromptWindowOpener({ windows: chrome.windows, getURL: (path) => chrome.runtime.getURL(path) })
    : undefined,
});

if (repromptWindowsAvailable && router.repromptGate) {
  wireRepromptLifecycle(router.repromptGate, {
    webNavigation: chrome.webNavigation,
    tabs: chrome.tabs,
    windows: chrome.windows,
  });
}

if (typeof chrome !== "undefined" && chrome.runtime?.onMessage) {
  chrome.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (
      message &&
      typeof message === "object" &&
      "type" in message &&
      typeof (message as { type: unknown }).type === "string" &&
      (message as { type: string }).type.startsWith("offscreen:")
    ) {
      return false;
    }
    void router.handleRuntimeMessage(message, sender).then(sendResponse);
    return true;
  });
}

if (typeof chrome !== "undefined" && chrome.alarms?.onAlarm) {
  chrome.alarms.onAlarm.addListener((alarm) => {
    void router.handleAlarm(alarm.name);
  });
}

async function quickFillTab(tabId: number): Promise<void> {
  await router.startQuickFill(tabId);
}

if (typeof chrome !== "undefined" && chrome.commands?.onCommand) {
  chrome.commands.onCommand.addListener((command, tab) => {
    if (command !== "quick-fill") {
      return;
    }
    if (tab?.id !== undefined) {
      void quickFillTab(tab.id).catch(() => {});
      return;
    }
    void chrome.tabs
      .query({ active: true, currentWindow: true })
      .then((tabs) => {
        const activeId = tabs[0]?.id;
        if (activeId !== undefined) {
          return quickFillTab(activeId);
        }
        return undefined;
      })
      .catch(() => {});
  });
}
