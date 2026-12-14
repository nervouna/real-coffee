import type { PopupController } from "../controller.ts";
import { expiryRowText, formatWeakReasons } from "../format.ts";
import type { PopupState } from "../types.ts";
import { el, icon } from "./dom.ts";

export function renderWatchtowerView(state: PopupState, controller: PopupController): HTMLElement {
  if (state.watchtowerLoading) {
    return el("section", { className: "wt-view" }, [
      el("p", { className: "notice notice-info", text: "Analyzing vault security..." }),
    ]);
  }

  if (state.watchtowerUnsupported) {
    return el("section", { className: "wt-view" }, [
      el("h2", { className: "panel-title", text: "Watchtower" }),
      el("p", {
        className: "notice notice-info",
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
    return el("section", { className: "wt-view" }, [
      el("h2", { className: "panel-title", text: "Watchtower" }),
      el("button", {
        type: "button",
        className: "btn btn-primary",
        text: "Analyze Vault",
        onClick: () => void controller.loadWatchtower(),
      }),
    ]);
  }

  const summary = el("div", { className: "card" }, [
    summaryRow("Total Logins", report.totalLogins),
    summaryRow("Weak Passwords", report.weakPasswords.length),
    summaryRow("Reused Passwords", report.reusedItemCount),
    summaryRow("Missing 2FA", report.missingTwoFactor.length),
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
    summary,
  ];

  if (report.weakPasswords.length > 0) {
    sections.push(
      findingsSection(
        "Weak Passwords",
        report.weakPasswords.map((finding) =>
          findingRow(
            finding.itemId,
            finding.itemName,
            `${finding.username ?? "No username"} • ${formatWeakReasons(finding.assessment.reasons)}`,
            el("span", { className: "chip chip-warn", text: finding.assessment.strength }),
            controller,
          ),
        ),
      ),
    );
  }

  if (report.reusedPasswordGroups.length > 0) {
    sections.push(
      findingsSection(
        "Reused Passwords",
        report.reusedPasswordGroups.flatMap((group, idx) =>
          group.items.map((item) =>
            findingRow(
              item.itemId,
              item.itemName,
              item.username ?? "No username",
              el("span", { className: "chip chip-warn", text: `Group ${idx + 1}` }),
              controller,
            ),
          ),
        ),
      ),
    );
  }

  if (report.missingTwoFactor.length > 0) {
    sections.push(
      findingsSection(
        "Missing 2FA",
        report.missingTwoFactor.map((item) =>
          findingRow(
            item.itemId,
            item.itemName,
            item.username ?? "No username",
            el("span", { className: "chip", text: "No TOTP" }),
            controller,
          ),
        ),
      ),
    );
  }

  if (report.expiringCredentials.length > 0) {
    sections.push(
      findingsSection(
        "Expiring API Credentials",
        report.expiringCredentials.map((credential) =>
          findingRow(
            credential.itemId,
            credential.itemName,
            `${credential.username ?? "No key ID"} • ${credential.expiry}`,
            el("span", { className: "chip chip-warn", text: expiryRowText(credential.expiry) }),
            controller,
          ),
        ),
      ),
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
        className: "notice notice-success",
        text: "All inspected logins have strong, unique passwords with 2FA enabled.",
      }),
    );
  }

  return el("section", { className: "wt-view" }, sections);
}

function summaryRow(label: string, value: number): HTMLElement {
  return el("div", { className: "set-row" }, [
    el("span", { className: "lbl", text: label }),
    el("span", { className: "valtxt", text: String(value) }),
  ]);
}

function findingsSection(caption: string, rows: HTMLElement[]): HTMLElement {
  return el("div", {}, [
    el("div", { className: "cap", text: caption }),
    el("div", { className: "card list" }, rows),
  ]);
}

function findingRow(
  itemId: string,
  name: string,
  sub: string,
  badge: HTMLElement,
  controller: PopupController,
): HTMLElement {
  return el("button", {
    type: "button",
    className: "item compact item-btn",
    onClick: () => void controller.jumpToWatchtowerItem(itemId),
  }, [
    el("div", { className: "meta" }, [
      el("div", { className: "name" }, [el("span", { className: "item-title", text: name })]),
      el("div", { className: "user", text: sub }),
    ]),
    badge,
    icon("chev"),
  ]);
}
