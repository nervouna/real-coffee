import { createChromePopupEnvironment } from "./chromeEnv.ts";
import { PopupController } from "./controller.ts";
import type { PopupState } from "./types.ts";
import { renderAuthView } from "./views/authView.ts";
import { clearEl, el, updateTotpWidgetsInDom } from "./views/dom.ts";
import { renderGeneratorView } from "./views/generatorView.ts";
import { renderHeader, renderTabBar } from "./views/headerView.ts";
import { renderMatchesView } from "./views/matchesView.ts";
import { renderSettingsView } from "./views/settingsView.ts";
import { renderVaultItemsListInto, renderVaultView } from "./views/vaultView.ts";
import { renderWatchtowerView } from "./views/watchtowerView.ts";

function isOnlyTotpChanged(prev: PopupState | null, next: PopupState): boolean {
  if (!prev) {
    return false;
  }
  return (
    prev.loading === next.loading &&
    prev.busyAction === next.busyAction &&
    prev.status === next.status &&
    prev.activeViewTab === next.activeViewTab &&
    prev.showSettingsInAuth === next.showSettingsInAuth &&
    prev.notice === next.notice &&
    prev.matches === next.matches &&
    prev.selectedItem === next.selectedItem &&
    prev.itemFormMode === next.itemFormMode &&
    prev.totpByItemId !== next.totpByItemId
  );
}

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
      prev.folderFilter !== next.folderFilter ||
      prev.apiKeyItemIds !== next.apiKeyItemIds)
  );
}

function renderPopup(
  root: HTMLElement,
  state: PopupState,
  controller: PopupController,
): void {
  clearEl(root);
  root.appendChild(renderHeader(state, controller));

  if (state.notice) {
    const noticeClass =
      state.notice.kind === "error"
        ? "notice notice-error"
        : state.notice.kind === "success"
          ? "notice notice-success"
          : "notice notice-info";
    root.appendChild(
      el("div", { className: noticeClass, attrs: { role: "status" } }, [
        el("span", { text: state.notice.message }),
      ]),
    );
  }

  if (state.loading) {
    root.appendChild(
      el("section", { className: "panel" }, [
        el("p", { className: "muted", text: "Loading vault status..." }),
      ]),
    );
    return;
  }

  const unlocked = state.status?.status === "unlocked";
  if (!unlocked) {
    root.appendChild(
      state.showSettingsInAuth
        ? renderSettingsView(state, controller)
        : renderAuthView(state, controller),
    );
    return;
  }

  root.appendChild(renderTabBar(state, controller));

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
  root.appendChild(body);
}

export function mountPopup(root: HTMLElement): () => void {
  const controller = new PopupController(createChromePopupEnvironment());
  let prevState: PopupState | null = null;

  const unsubscribe = controller.subscribe((state) => {
    if (isOnlyTotpChanged(prevState, state) && updateTotpWidgetsInDom(root, state.totpByItemId)) {
      prevState = state;
      return;
    }

    if (isVaultSearchOnlyChanged(prevState, state)) {
      const container = root.querySelector<HTMLElement>("#vault-items-container");
      if (container) {
        renderVaultItemsListInto(container, state, controller);
        const chipBtns = root.querySelectorAll<HTMLButtonElement>(".filter-chips .chip-btn");
        const order = ["all", "login", "apiKey", "secureNote"];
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
