import type { PopupController } from "../controller.ts";
import { formatTransportLabel } from "../format.ts";
import type { PopupState, PopupTab } from "../types.ts";
import { el, icon } from "./dom.ts";
import type { IconName } from "./dom.ts";

function iconButton(
  name: IconName,
  label: string,
  options: { onClick: () => void; disabled?: boolean; pressed?: boolean },
): HTMLButtonElement {
  const attrs: Record<string, string> = { "aria-label": label, title: label };
  if (options.pressed !== undefined) {
    attrs["aria-pressed"] = options.pressed ? "true" : "false";
  }
  return el(
    "button",
    {
      type: "button",
      className: options.pressed ? "ib on" : "ib",
      disabled: options.disabled,
      attrs,
      onClick: options.onClick,
    },
    [icon(name)],
  );
}

export function renderHeader(state: PopupState, controller: PopupController): HTMLElement {
  const status = state.status;
  const transportText = status ? formatTransportLabel(status.transport) : "Connecting...";

  const actions: HTMLElement[] = [];
  if (status?.status === "unlocked") {
    actions.push(
      iconButton("sync", state.busyAction === "sync" ? "Syncing..." : "Sync", {
        disabled: state.busyAction === "sync",
        onClick: () => void controller.sync(),
      }),
      iconButton("lock", "Lock", {
        disabled: state.busyAction === "lock",
        onClick: () => void controller.lock(),
      }),
    );
  } else {
    actions.push(
      iconButton("gear", "Settings", {
        pressed: state.showSettingsInAuth,
        onClick: () => controller.setShowSettingsInAuth(!state.showSettingsInAuth),
      }),
    );
  }

  return el("header", { className: "topbar" }, [
    el("div", { className: "brand-mark" }, [icon("bean")]),
    el("h1", { className: "brand", text: "Real Coffee" }),
    el("span", { className: "spacer" }),
    el("span", { className: "chip", text: transportText }),
    ...actions,
  ]);
}

const TABS: Array<{ id: PopupTab; label: string }> = [
  { id: "matches", label: "This Site" },
  { id: "vault", label: "Vault" },
  { id: "generator", label: "Generator" },
  { id: "watchtower", label: "Watchtower" },
];

export function renderTabBar(state: PopupState, controller: PopupController): HTMLElement {
  const tabButton = (
    id: PopupTab,
    options: { label: string; icon?: IconName },
  ): HTMLButtonElement => {
    const selected = state.activeViewTab === id;
    const base = options.icon ? "tab-btn tab-icon" : "tab-btn";
    const attrs: Record<string, string> = {
      role: "tab",
      "aria-selected": selected ? "true" : "false",
    };
    if (options.icon) {
      attrs["aria-label"] = options.label;
      attrs.title = options.label;
    }
    return el(
      "button",
      {
        type: "button",
        className: selected ? `${base} is-active` : base,
        text: options.icon ? undefined : options.label,
        attrs,
        onClick: () => void controller.setActiveViewTab(id),
      },
      options.icon ? [icon(options.icon)] : [],
    );
  };
  return el("nav", { className: "tabs", attrs: { role: "tablist", "aria-label": "Popup sections" } }, [
    ...TABS.map((tab) => tabButton(tab.id, { label: tab.label })),
    el("span", { className: "spacer", attrs: { "aria-hidden": "true" } }),
    tabButton("settings", { label: "Settings", icon: "gear" }),
  ]);
}
