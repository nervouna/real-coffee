import type { PopupController } from "../controller.ts";
import { formatUriHost, isWebUrl } from "../format.ts";
import type { PopupState } from "../types.ts";
import { createTotpWidget, el } from "./dom.ts";

export function renderMatchesView(state: PopupState, controller: PopupController): HTMLElement {
  const url = state.activeTab.url;
  const isWeb = isWebUrl(url);
  const hostText = isWeb ? formatUriHost(url) : "No web page in active tab";

  const header = el("div", { className: "section-header" }, [
    el("div", { className: "site-pill", text: hostText }),
    el("button", {
      type: "button",
      className: "btn btn-sm",
      text: "Refresh",
      onClick: () => void controller.refreshMatches(),
    }),
  ]);

  if (!isWeb) {
    return el("section", { className: "panel" }, [
      header,
      el("p", {
        className: "muted",
        text: "Open an http:// or https:// page to see matching logins, or browse all items in the Vault tab.",
      }),
      el("button", {
        type: "button",
        className: "btn btn-primary",
        text: "Browse Vault",
        onClick: () => void controller.setActiveViewTab("vault"),
      }),
    ]);
  }

  if (state.matchesLoading) {
    return el("section", { className: "panel" }, [
      header,
      el("p", { className: "muted", text: "Loading site matches..." }),
    ]);
  }

  const matches = state.matches.filter((item) => item.isApiCredential !== true);

  if (matches.length === 0) {
    return el("section", { className: "panel" }, [
      header,
      el("p", { className: "muted", text: `No logins matched ${hostText}.` }),
      el("div", { className: "row-actions" }, [
        el("button", {
          type: "button",
          className: "btn btn-primary",
          text: "+ New Login for Site",
          onClick: () => {
            void controller.setActiveViewTab("vault");
            controller.openCreateItem("createLogin");
          },
        }),
        el("button", {
          type: "button",
          className: "btn",
          text: "Search Vault",
          onClick: () => void controller.setActiveViewTab("vault"),
        }),
      ]),
    ]);
  }

  const cards = matches.map((item) => {
    const totpEntry = item.hasTotp ? state.totpByItemId[item.id] : undefined;
    const cardChildren: HTMLElement[] = [
      el("div", { className: "card-head" }, [
        el("button", {
          type: "button",
          className: "item-link",
          text: item.favorite ? `★ ${item.name}` : item.name,
          onClick: () => {
            void controller.setActiveViewTab("vault");
            void controller.openItemDetail(item.id);
          },
        }),
        el("span", {
          className: "chip",
          text: item.domainMatched ? "Domain match" : "Match",
        }),
      ]),
      el("div", {
        className: "item-sub",
        text: item.username ?? "No username",
      }),
    ];

    if (totpEntry) {
      cardChildren.push(
        createTotpWidget(totpEntry, (id) => {
          void controller.copyItemTotp(id);
        }),
      );
    }

    cardChildren.push(
      el("div", { className: "card-actions" }, [
        el("button", {
          type: "button",
          className: "btn btn-primary btn-sm",
          text: state.busyAction === `fill:${item.id}` ? "Filling..." : "Fill",
          disabled: state.busyAction === `fill:${item.id}`,
          onClick: () => void controller.fillItem(item.id),
        }),
        el("button", {
          type: "button",
          className: "btn btn-sm",
          text: "Copy User",
          disabled: !item.username,
          onClick: () => {
            if (item.username) {
              void controller.copyText(item.username, "username", false, item.id);
            }
          },
        }),
        el("button", {
          type: "button",
          className: "btn btn-sm",
          text: "Copy Pass",
          onClick: () => void controller.copyItemPassword(item.id),
        }),
        el("button", {
          type: "button",
          className: "btn btn-ghost btn-sm",
          text: "Details",
          onClick: () => {
            void controller.setActiveViewTab("vault");
            void controller.openItemDetail(item.id);
          },
        }),
      ]),
    );

    return el("article", { className: "item-card" }, cardChildren);
  });

  return el("section", { className: "panel" }, [header, el("div", { className: "card-list" }, cards)]);
}
