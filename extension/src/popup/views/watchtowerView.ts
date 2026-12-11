import type { PopupController } from "../controller.ts";
import { expiryRowText, formatWeakReasons } from "../format.ts";
import type { PopupState } from "../types.ts";
import { el } from "./dom.ts";

export function renderWatchtowerView(state: PopupState, controller: PopupController): HTMLElement {
  if (state.watchtowerLoading) {
    return el("section", { className: "panel" }, [
      el("p", { className: "muted", text: "Analyzing vault security..." }),
    ]);
  }

  if (state.watchtowerUnsupported) {
    return el("section", { className: "panel" }, [
      el("h2", { className: "panel-title", text: "Watchtower" }),
      el("p", {
        className: "info-box",
        text: "Watchtower analysis runs in Standalone WASM mode. Use RealCoffee.app Watchtower when connected via Desktop Bridge, or switch transport in Settings.",
      }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Open Settings",
        onClick: () => void controller.setActiveViewTab("settings"),
      }),
    ]);
  }

  const report = state.watchtowerReport;
  if (!report) {
    return el("section", { className: "panel" }, [
      el("h2", { className: "panel-title", text: "Watchtower" }),
      el("button", {
        type: "button",
        className: "btn btn-primary",
        text: "Analyze Vault",
        onClick: () => void controller.loadWatchtower(),
      }),
    ]);
  }

  const summaryGrid = el("div", { className: "wt-grid" }, [
    metricCard("Total Logins", report.totalLogins),
    metricCard("Weak Passwords", report.weakPasswords.length),
    metricCard("Reused Passwords", report.reusedItemCount),
    metricCard("Missing 2FA", report.missingTwoFactor.length),
  ]);

  const sections: HTMLElement[] = [
    el("div", { className: "section-header" }, [
      el("h2", { className: "panel-title", text: "Watchtower" }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Refresh",
        onClick: () => void controller.loadWatchtower(),
      }),
    ]),
    summaryGrid,
  ];

  if (report.weakPasswords.length > 0) {
    sections.push(
      el("div", { className: "wt-section" }, [
        el("h3", { className: "wt-heading", text: "Weak Passwords" }),
        ...report.weakPasswords.map((finding) =>
          el("button", {
            type: "button",
            className: "vault-row",
            onClick: () => void controller.jumpToWatchtowerItem(finding.itemId),
          }, [
            el("div", { className: "vault-row-main" }, [
              el("span", { className: "vault-row-title", text: finding.itemName }),
              el("span", {
                className: "vault-row-sub",
                text: `${finding.username ?? "No username"} • ${formatWeakReasons(finding.assessment.reasons)}`,
              }),
            ]),
            el("span", { className: "chip chip-warn", text: finding.assessment.strength }),
          ]),
        ),
      ]),
    );
  }

  if (report.reusedPasswordGroups.length > 0) {
    sections.push(
      el("div", { className: "wt-section" }, [
        el("h3", { className: "wt-heading", text: "Reused Passwords" }),
        ...report.reusedPasswordGroups.flatMap((group, idx) =>
          group.items.map((item) =>
            el("button", {
              type: "button",
              className: "vault-row",
              onClick: () => void controller.jumpToWatchtowerItem(item.itemId),
            }, [
              el("div", { className: "vault-row-main" }, [
                el("span", { className: "vault-row-title", text: item.itemName }),
                el("span", {
                  className: "vault-row-sub",
                  text: item.username ?? "No username",
                }),
              ]),
              el("span", { className: "chip chip-warn", text: `Group ${idx + 1}` }),
            ]),
          ),
        ),
      ]),
    );
  }

  if (report.missingTwoFactor.length > 0) {
    sections.push(
      el("div", { className: "wt-section" }, [
        el("h3", { className: "wt-heading", text: "Missing 2FA" }),
        ...report.missingTwoFactor.map((item) =>
          el("button", {
            type: "button",
            className: "vault-row",
            onClick: () => void controller.jumpToWatchtowerItem(item.itemId),
          }, [
            el("div", { className: "vault-row-main" }, [
              el("span", { className: "vault-row-title", text: item.itemName }),
              el("span", {
                className: "vault-row-sub",
                text: item.username ?? "No username",
              }),
            ]),
            el("span", { className: "chip", text: "No TOTP" }),
          ]),
        ),
      ]),
    );
  }

  if (report.expiringCredentials.length > 0) {
    sections.push(
      el("div", { className: "wt-section" }, [
        el("h3", { className: "wt-heading", text: "Expiring API Credentials" }),
        ...report.expiringCredentials.map((credential) =>
          el("button", {
            type: "button",
            className: "vault-row",
            onClick: () => void controller.jumpToWatchtowerItem(credential.itemId),
          }, [
            el("div", { className: "vault-row-main" }, [
              el("span", { className: "vault-row-title", text: credential.itemName }),
              el("span", {
                className: "vault-row-sub",
                text: `${credential.username ?? "No key ID"} • ${credential.expiry}`,
              }),
            ]),
            el("span", { className: "chip chip-warn", text: expiryRowText(credential.expiry) }),
          ]),
        ),
      ]),
    );
  }

  if (
    report.weakPasswords.length === 0 &&
    report.reusedPasswordGroups.length === 0 &&
    report.missingTwoFactor.length === 0 &&
    report.expiringCredentials.length === 0
  ) {
    sections.push(
      el("p", {
        className: "info-box",
        text: "All inspected logins have strong, unique passwords with 2FA enabled.",
      }),
    );
  }

  return el("section", { className: "panel" }, sections);
}

function metricCard(label: string, value: number): HTMLElement {
  return el("div", { className: "wt-card" }, [
    el("div", { className: "wt-value", text: String(value) }),
    el("div", { className: "wt-label", text: label }),
  ]);
}
