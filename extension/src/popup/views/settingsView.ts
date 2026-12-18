import type { PopupController } from "../controller.ts";
import type { UriMatchMode, VaultTransportPreference } from "../../shared/types.ts";
import type { PopupState } from "../types.ts";
import { el, icon } from "./dom.ts";

export function renderSettingsView(state: PopupState, controller: PopupController): HTMLElement {
  const settings = state.settings;
  const bridgeMode = state.status
    ? state.status.transport === "native"
    : settings.transportPreference === "native";

  const transportSelect = el("select", { id: "set-transport", className: "set-select-input" }, [
    el("option", { value: "auto", text: "Auto (Prefer Desktop Touch ID)" }),
    el("option", { value: "wasm", text: "Standalone WASM only" }),
    el("option", { value: "native", text: "Desktop Bridge only" }),
  ]);
  transportSelect.value = settings.transportPreference;
  transportSelect.addEventListener("change", () => {
    void controller.updateSettings({
      transportPreference: transportSelect.value as VaultTransportPreference,
    });
  });

  const serverInput = el("input", {
    id: "set-server",
    type: "url",
    className: "input",
    value: settings.serverUrl,
  });

  const lockTimeoutInput = el("input", {
    id: "set-lock-timeout",
    type: "number",
    className: "input input-sm set-num",
    value: String(settings.lockTimeoutMinutes),
    attrs: { min: "0", max: "1440" },
  });
  lockTimeoutInput.addEventListener("change", () => {
    const minutes = Math.max(0, Number(lockTimeoutInput.value) || 0);
    void controller.updateSettings({ lockTimeoutMinutes: minutes });
  });

  const clipboardClearInput = el("input", {
    id: "set-clipboard-clear",
    type: "number",
    className: "input input-sm set-num",
    value: String(settings.clipboardClearSeconds),
    attrs: { min: "0", max: "600" },
  });
  clipboardClearInput.addEventListener("change", () => {
    const seconds = Math.max(0, Number(clipboardClearInput.value) || 0);
    void controller.updateSettings({ clipboardClearSeconds: seconds });
  });

  const uriMatchSelect = el("select", { id: "set-uri-match", className: "set-select-input" }, [
    el("option", { value: "baseDomain", text: "Base domain" }),
    el("option", { value: "host", text: "Host" }),
    el("option", { value: "startsWith", text: "Starts with" }),
    el("option", { value: "exact", text: "Exact" }),
    el("option", { value: "regularExpression", text: "Regular expression" }),
    el("option", { value: "never", text: "Never" }),
  ]);
  uriMatchSelect.value = settings.defaultUriMatchMode;
  uriMatchSelect.addEventListener("change", () => {
    void controller.updateSettings({
      defaultUriMatchMode: uriMatchSelect.value as UriMatchMode,
    });
  });

  const autoCopyTotpBox = el("input", {
    id: "set-autocopy-totp",
    type: "checkbox",
    className: "switch",
    checked: state.preferences.autoCopyTotp,
    attrs: { role: "switch", "aria-checked": String(state.preferences.autoCopyTotp) },
  });
  autoCopyTotpBox.addEventListener("change", () => {
    autoCopyTotpBox.setAttribute("aria-checked", String(autoCopyTotpBox.checked));
    void controller.setAutoCopyTotp(autoCopyTotpBox.checked);
  });

  const autofillLoadBox = el("input", {
    id: "set-autofill-load",
    type: "checkbox",
    className: "switch",
    checked: settings.autofillOnPageLoad,
    attrs: { role: "switch", "aria-checked": String(settings.autofillOnPageLoad) },
  });
  autofillLoadBox.addEventListener("change", () => {
    autofillLoadBox.setAttribute("aria-checked", String(autofillLoadBox.checked));
    void controller.updateSettings({ autofillOnPageLoad: autofillLoadBox.checked });
  });

  const inlineMenuBox = el("input", {
    id: "set-inline-menu",
    type: "checkbox",
    className: "switch",
    checked: settings.showInlineMenu,
    attrs: { role: "switch", "aria-checked": String(settings.showInlineMenu) },
  });
  inlineMenuBox.addEventListener("change", () => {
    inlineMenuBox.setAttribute("aria-checked", String(inlineMenuBox.checked));
    void controller.updateSettings({ showInlineMenu: inlineMenuBox.checked });
  });

  const saveLoginsBox = el("input", {
    id: "set-save-logins",
    type: "checkbox",
    className: "switch",
    checked: settings.askToSaveLogins,
    attrs: { role: "switch", "aria-checked": String(settings.askToSaveLogins) },
  });
  saveLoginsBox.addEventListener("change", () => {
    saveLoginsBox.setAttribute("aria-checked", String(saveLoginsBox.checked));
    void controller.updateSettings({ askToSaveLogins: saveLoginsBox.checked });
  });

  const serverForm = el("form", { className: "inline-input-row" }, [
    serverInput,
    el("button", { type: "submit", className: "btn btn-sm", text: "Save" }),
  ]);
  serverForm.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.updateSettings({ serverUrl: serverInput.value.trim() });
  });

  const row = (label: string, forId: string, control: HTMLElement | HTMLElement[]): HTMLElement =>
    el("div", { className: "set-row" }, [
      el("label", { className: "lbl", text: label, attrs: { for: forId } }),
      ...(Array.isArray(control) ? control : [control]),
    ]);
  const selectValue = (select: HTMLElement): HTMLElement =>
    el("span", { className: "set-select" }, [select, icon("down")]);
  const section = (caption: string, rows: HTMLElement[]): HTMLElement =>
    el("div", { className: "set-section" }, [
      el("div", { className: "cap", text: caption }),
      el("div", { className: "card" }, rows),
    ]);

  const email = state.status?.status === "unlocked" ? state.status.email : null;
  const connectionRows: HTMLElement[] = [];
  if (email) {
    connectionRows.push(
      el("div", { className: "set-row" }, [
        el("span", { className: "lbl", text: "Account" }),
        el("span", { className: "valtxt", text: email }),
      ]),
    );
  }
  connectionRows.push(
    el("div", { className: "set-row set-row-stack" }, [
      el("label", { className: "lbl", text: "Server", attrs: { for: "set-server" } }),
      serverForm,
    ]),
    row("Transport", "set-transport", selectValue(transportSelect)),
  );

  const children: HTMLElement[] = [
    el("div", { className: "settings-view" }, [
      section("Connection", connectionRows),
      section("Autofill", [
        row("Auto-copy TOTP on fill", "set-autocopy-totp", autoCopyTotpBox),
        row("Autofill on page load", "set-autofill-load", autofillLoadBox),
        row("Show inline autofill menu", "set-inline-menu", inlineMenuBox),
        row("Ask to save new logins", "set-save-logins", saveLoginsBox),
        row("Default URI Match Mode", "set-uri-match", selectValue(uriMatchSelect)),
      ]),
      section("Security", [
        bridgeMode
          ? el("div", { className: "set-row" }, [
              el("span", {
                id: "set-lock-note",
                className: "lbl",
                text: "Idle lock follows the Mac app's Auto-lock setting",
              }),
            ])
          : row("Idle lock timeout (min)", "set-lock-timeout", lockTimeoutInput),
        row("Clipboard clear (sec)", "set-clipboard-clear", clipboardClearInput),
      ]),
      section("Browser Bridge", [
        el("div", { className: "set-row set-row-stack" }, [
          el("label", {
            className: "lbl",
            text: "Extension ID (Browser Bridge)",
            attrs: { for: "extension-id-value" },
          }),
          el("div", { className: "inline-input-row" }, [
            el("input", {
              id: "extension-id-value",
              type: "text",
              className: "input mono input-sm",
              value: state.extensionId || "Unavailable",
              attrs: { readonly: "true" },
            }),
            el("button", {
              type: "button",
              className: "btn btn-sm",
              text: "Copy ID",
              disabled: !state.extensionId,
              onClick: () => void controller.copyExtensionId(),
            }),
          ]),
          el("p", {
            className: "muted-sm",
            text: "Paste into RealCoffee.app -> Settings -> Browser Bridge.",
          }),
        ]),
      ]),
    ]),
  ];

  if (state.status && state.status.status !== "signedOut" && state.status.transport === "wasm") {
    children.push(
      el("button", {
        type: "button",
        className: "btn btn-block",
        text: "Sign Out Standalone Vault",
        onClick: () => void controller.signOut(),
      }),
    );
  }

  return el("section", { className: "settings-panel" }, children);
}
