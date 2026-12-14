import { createChromePopupEnvironment } from "./chromeEnv.ts";
import { PopupController } from "./controller.ts";
import type { PopupState } from "./types.ts";
import { renderAuthView } from "./views/authView.ts";
import { clearEl, el, updateTotpWidgetsInDom } from "./views/dom.ts";
import { isTotpTick } from "./renderPolicy.ts";
import { renderGeneratorView } from "./views/generatorView.ts";
import { renderHeader, renderTabBar } from "./views/headerView.ts";
import { renderMatchesView } from "./views/matchesView.ts";
import { renderRepromptView } from "./views/repromptView.ts";
import { renderSettingsView } from "./views/settingsView.ts";
import { renderVaultItemsListInto, renderVaultView } from "./views/vaultView.ts";
import { renderWatchtowerView } from "./views/watchtowerView.ts";

function isVaultSearchOnlyChanged(prev: PopupState | null, next: PopupState): boolean {
  if (!prev) {
    return false;
  }
  return (
    prev.status?.status === "unlocked" &&
    next.status?.status === "unlocked" &&
    prev.activeViewTab === "vault" &&
    next.activeViewTab === "vault" &&
    prev.itemFormMode === "none" &&
    next.itemFormMode === "none" &&
    prev.selectedItem === null &&
    next.selectedItem === null &&
    prev.notice === next.notice &&
    prev.busyAction === next.busyAction &&
    prev.folders === next.folders &&
    prev.foldersUnsupported === next.foldersUnsupported &&
    (prev.searchQuery !== next.searchQuery ||
      prev.searchResults !== next.searchResults ||
      prev.searchLoading !== next.searchLoading ||
      prev.typeFilter !== next.typeFilter ||
      prev.folderFilter !== next.folderFilter)
  );
}

function renderPopup(
  root: HTMLElement,
  state: PopupState,
  controller: PopupController,
): void {
  const focus = captureFocus(root);
  clearEl(root);
  buildPopup(root, state, controller);
  recordRenderedValues(root);
  restoreFocus(root, focus);
}

const renderedValues = new WeakMap<Element, string>();

function recordRenderedValues(root: HTMLElement): void {
  for (const tag of ["input", "textarea"]) {
    for (const node of Array.from(root.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>(tag))) {
      renderedValues.set(node, node.value);
    }
  }
}

interface FocusSnapshot {
  id: string;
  value: string;
  renderedValue: string | undefined;
  start: number | null;
  end: number | null;
  direction: "forward" | "backward" | "none" | null;
}

const NON_TEXT_INPUT_TYPES = new Set([
  "checkbox",
  "radio",
  "button",
  "submit",
  "reset",
  "file",
  "image",
  "color",
]);

function captureFocus(root: HTMLElement): FocusSnapshot | null {
  const active = document.activeElement as HTMLInputElement | HTMLTextAreaElement | null;
  if (!active || !active.id || !root.contains(active)) {
    return null;
  }
  const tag = active.tagName;
  if (tag !== "INPUT" && tag !== "TEXTAREA") {
    return null;
  }
  if (tag === "INPUT" && NON_TEXT_INPUT_TYPES.has((active as HTMLInputElement).type)) {
    return null;
  }
  return {
    id: active.id,
    value: active.value,
    renderedValue: renderedValues.get(active),
    start: active.selectionStart ?? null,
    end: active.selectionEnd ?? null,
    direction: active.selectionDirection ?? null,
  };
}

function restoreFocus(root: HTMLElement, snapshot: FocusSnapshot | null): void {
  if (!snapshot) {
    return;
  }
  const target = root.querySelector<HTMLInputElement | HTMLTextAreaElement>(`#${snapshot.id}`);
  if (!target || target.disabled) {
    return;
  }
  const stateChangedValue =
    snapshot.renderedValue !== undefined &&
    target.value !== snapshot.renderedValue &&
    target.value !== snapshot.value;
  if (!stateChangedValue && target.value !== snapshot.value) {
    target.value = snapshot.value;
  }
  target.focus();
  if (stateChangedValue) {
    return;
  }
  if (snapshot.start !== null && snapshot.end !== null) {
    target.setSelectionRange(snapshot.start, snapshot.end, snapshot.direction ?? undefined);
  }
}

function buildPopup(
  root: HTMLElement,
  state: PopupState,
  controller: PopupController,
): void {
  root.appendChild(renderHeader(state, controller));

  const content = el("div", { className: "content" });
  const showTabs = !state.loading && state.status?.status === "unlocked" && !state.reprompt;
  if (showTabs) {
    root.appendChild(renderTabBar(state, controller));
  }
  root.appendChild(content);

  if (state.notice) {
    const noticeClass =
      state.notice.kind === "error"
        ? "notice notice-error"
        : state.notice.kind === "success"
          ? "notice notice-success"
          : "notice notice-info";
    content.appendChild(
      el("div", { className: noticeClass, attrs: { role: "status" } }, [
        el("span", { text: state.notice.message }),
      ]),
    );
  }

  if (state.loading) {
    content.appendChild(
      el("section", { className: "panel" }, [
        el("p", { className: "muted", text: "Loading vault status..." }),
      ]),
    );
    return;
  }

  const unlocked = state.status?.status === "unlocked";
  if (!unlocked) {
    content.appendChild(
      state.showSettingsInAuth
        ? renderSettingsView(state, controller)
        : renderAuthView(state, controller),
    );
    return;
  }

  if (state.reprompt) {
    content.appendChild(renderRepromptView(state, controller));
    return;
  }

  let body: HTMLElement;
  switch (state.activeViewTab) {
    case "matches":
      body = renderMatchesView(state, controller);
      break;
    case "vault":
      body = renderVaultView(state, controller);
      break;
    case "generator":
      body = renderGeneratorView(state, controller);
      break;
    case "watchtower":
      body = renderWatchtowerView(state, controller);
      break;
    case "settings":
      body = renderSettingsView(state, controller);
      break;
  }
  content.appendChild(body);
}

export function mountPopup(
  root: HTMLElement,
  controller: PopupController = new PopupController(createChromePopupEnvironment()),
): () => void {
  let prevState: PopupState | null = null;

  const unsubscribe = controller.subscribe((state) => {
    if (isTotpTick(prevState, state)) {
      updateTotpWidgetsInDom(root, state.totpByItemId);
      prevState = state;
      return;
    }

    if (isVaultSearchOnlyChanged(prevState, state)) {
      const container = root.querySelector<HTMLElement>("#vault-items-container");
      if (container) {
        renderVaultItemsListInto(container, state, controller);
        const chipBtns = root.querySelectorAll<HTMLButtonElement>(".filter-chips .chip-btn");
        const order = ["all", "login", "secureNote", "apiCredential"];
        chipBtns.forEach((btn, idx) => {
          btn.className = order[idx] === state.typeFilter ? "chip-btn is-active" : "chip-btn";
        });
        prevState = state;
        return;
      }
    }

    renderPopup(root, state, controller);
    prevState = state;
  });

  renderPopup(root, controller.getState(), controller);
  void controller.initialize();

  const timerId = setInterval(() => {
    void controller.tickTotp();
  }, 1000);

  return () => {
    clearInterval(timerId);
    unsubscribe();
  };
}

if (typeof document !== "undefined") {
  const appRoot = document.getElementById("app");
  if (appRoot) {
    const cleanup = mountPopup(appRoot);
    if (typeof window !== "undefined") {
      window.addEventListener("pagehide", cleanup, { once: true });
    }
  }
}
