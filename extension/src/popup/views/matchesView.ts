import type { PopupController } from "../controller.ts";
import { formatUriHost, isWebUrl } from "../format.ts";
import { requiresReprompt } from "../../shared/types.ts";
import type { PopupState } from "../types.ts";
import { createInlineTotp, el, icon, type IconName } from "./dom.ts";

function initialOf(text: string): string {
  const first = Array.from(text.trim())[0];
  return first ? first.toUpperCase() : "?";
}

function iconButton(
  label: string,
  glyph: IconName,
  onClick: () => void,
  disabled = false,
): HTMLElement {
  return el(
    "button",
    {
      type: "button",
      className: "ib",
      attrs: { "aria-label": label, title: label },
      disabled,
      onClick,
    },
    [icon(glyph)],
  );
}

export function renderMatchesView(state: PopupState, controller: PopupController): HTMLElement {
  const url = state.activeTab.url;
  const isWeb = isWebUrl(url);
  const hostText = isWeb ? formatUriHost(url) : "No web page in active tab";
  const matches = state.matches.filter((item) => item.isApiCredential !== true);
  const showCount = isWeb && !state.matchesLoading;

  const header = el("div", { className: "site" }, [
    isWeb ? el("span", { className: "avatar avatar-sm", text: initialOf(hostText) }) : null,
    el("span", { className: "site-host", text: hostText }),
    showCount ? el("span", { className: "site-count", text: String(matches.length) }) : null,
    el("span", { className: "spacer" }),
    iconButton("Refresh", "refresh", () => void controller.refreshMatches()),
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

  const rows = matches.map((item, index) => {
    const totpEntry = item.hasTotp ? state.totpByItemId[item.id] : undefined;
    const filling = state.busyAction === `fill:${item.id}`;
    const openDetail = () => {
      void controller.setActiveViewTab("vault");
      void controller.openItemDetail(item.id);
    };

    const meta: HTMLElement[] = [
      el("div", { className: "name" }, [
        el("button", {
          type: "button",
          className: "item-link",
          text: item.favorite ? `★ ${item.name}` : item.name,
          onClick: openDetail,
        }),
        requiresReprompt(item) ? icon("lock") : null,
        el("span", {
          className: "chip",
          text: item.domainMatched ? "Domain match" : "Match",
        }),
      ]),
      el("div", { className: "user", text: item.username ?? "No username" }),
    ];
    if (totpEntry) {
      meta.push(
        createInlineTotp(totpEntry, (id) => {
          void controller.copyItemTotp(id);
        }),
      );
    }

    return el("div", { className: "item" }, [
      el("span", { className: "avatar", text: initialOf(item.name) }),
      el("div", { className: "meta" }, meta),
      el("div", { className: "acts" }, [
        iconButton(
          "Copy username",
          "user",
          () => {
            if (item.username) {
              void controller.copyText(item.username, "username", false, item.id);
            }
          },
          !item.username,
        ),
        iconButton("Copy password", "key", () => void controller.copyItemPassword(item.id)),
        el("button", {
          type: "button",
          className: index === 0 ? "btn btn-primary btn-sm" : "btn btn-sm",
          text: filling ? "Filling..." : "Fill",
          disabled: filling,
          onClick: () => void controller.fillItem(item.id),
        }),
        iconButton("Details", "chev", openDetail),
      ]),
    ]);
  });

  return el("section", { className: "matches-view" }, [header, el("div", { className: "card list" }, rows)]);
}
