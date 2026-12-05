import type { PopupController } from "../controller.ts";
import { formatTransportLabel } from "../format.ts";
import type { PopupState, PopupTab } from "../types.ts";
import { el } from "./dom.ts";

export function renderHeader(state: PopupState, controller: PopupController): HTMLElement {
  const status = state.status;
  const transportText = status ? formatTransportLabel(status.transport) : "Connecting...";
  const transportClass =
    status?.transport === "native" ? "badge badge-native" : "badge badge-wasm";
  const accountText = status?.email
    ? status.baseUrl
      ? `${status.email} (${status.baseUrl})`
      : status.email
    : status?.status === "signedOut"
      ? "Not signed in"
      : "Vault";

  const actions: HTMLElement[] = [];
  if (status?.status === "unlocked") {
    actions.push(
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: state.busyAction === "sync" ? "Syncing..." : "Sync",
        disabled: state.busyAction === "sync",
        onClick: () => void controller.sync(),
      }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Lock",
        disabled: state.busyAction === "lock",
        onClick: () => void controller.lock(),
      }),
    );
  } else {
    actions.push(
      el("button", {
        type: "button",
        className: state.showSettingsInAuth ? "btn btn-sm btn-primary" : "btn btn-sm",
        text: state.showSettingsInAuth ? "Back" : "Settings",
        onClick: () => controller.setShowSettingsInAuth(!state.showSettingsInAuth),
      }),
    );
  }

  return el("header", { className: "topbar" }, [
    el("div", { className: "topbar-row" }, [
      el("div", { className: "brand" }, [
        el("h1", { text: "Real Coffee" }),
        el("span", { className: transportClass, text: transportText }),
      ]),
      el("div", { className: "topbar-actions" }, actions),
    ]),
    el("div", { className: "account-line", text: accountText }),
  ]);
}

const TABS: Array<{ id: PopupTab; label: string }> = [
  { id: "matches", label: "Matches" },
  { id: "vault", label: "Vault" },
  { id: "generator", label: "Generator" },
  { id: "watchtower", label: "Watchtower" },
  { id: "settings", label: "Settings" },
];

export function renderTabBar(state: PopupState, controller: PopupController): HTMLElement {
  return el(
    "nav",
    { className: "tabs", attrs: { role: "tablist", "aria-label": "Popup sections" } },
    TABS.map((tab) => {
      const selected = state.activeViewTab === tab.id;
      return el("button", {
        type: "button",
        className: selected ? "tab-btn is-active" : "tab-btn",
        text: tab.label,
        attrs: {
          role: "tab",
          "aria-selected": selected ? "true" : "false",
        },
        onClick: () => void controller.setActiveViewTab(tab.id),
      });
    }),
  );
}
