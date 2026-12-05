import type { PopupController } from "../controller.ts";
import type { UriMatchMode, VaultTransportPreference } from "../../shared/types.ts";
import type { PopupState } from "../types.ts";
import { el } from "./dom.ts";

export function renderSettingsView(state: PopupState, controller: PopupController): HTMLElement {
  const settings = state.settings;

  const transportSelect = el("select", { id: "set-transport", className: "input" }, [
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
    className: "input input-sm",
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
    className: "input input-sm",
    value: String(settings.clipboardClearSeconds),
    attrs: { min: "0", max: "600" },
  });
  clipboardClearInput.addEventListener("change", () => {
    const seconds = Math.max(0, Number(clipboardClearInput.value) || 0);
    void controller.updateSettings({ clipboardClearSeconds: seconds });
  });

  const uriMatchSelect = el("select", { id: "set-uri-match", className: "input" }, [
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
    checked: state.preferences.autoCopyTotp,
  });
  autoCopyTotpBox.addEventListener("change", () => {
    void controller.setAutoCopyTotp(autoCopyTotpBox.checked);
  });

  const autofillLoadBox = el("input", {
    id: "set-autofill-load",
    type: "checkbox",
    checked: settings.autofillOnPageLoad,
  });
  autofillLoadBox.addEventListener("change", () => {
    void controller.updateSettings({ autofillOnPageLoad: autofillLoadBox.checked });
  });

  const inlineMenuBox = el("input", {
    id: "set-inline-menu",
    type: "checkbox",
    checked: settings.showInlineMenu,
  });
  inlineMenuBox.addEventListener("change", () => {
    void controller.updateSettings({ showInlineMenu: inlineMenuBox.checked });
  });

  const saveLoginsBox = el("input", {
    id: "set-save-logins",
    type: "checkbox",
    checked: settings.askToSaveLogins,
  });
  saveLoginsBox.addEventListener("change", () => {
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

  const children: HTMLElement[] = [
    el("h2", { className: "panel-title", text: "Settings" }),
    el("div", { className: "form-stack" }, [
      el("label", { className: "field-label", text: "Transport Preference", attrs: { for: "set-transport" } }),
      transportSelect,
      el("label", { className: "field-label", text: "Server URL", attrs: { for: "set-server" } }),
      serverForm,
      el("div", { className: "inline-field" }, [
        el("label", {
          className: "field-label",
          text: "Idle lock timeout (min)",
          attrs: { for: "set-lock-timeout" },
        }),
        lockTimeoutInput,
      ]),
      el("div", { className: "inline-field" }, [
        el("label", {
          className: "field-label",
          text: "Clipboard clear (sec)",
          attrs: { for: "set-clipboard-clear" },
        }),
        clipboardClearInput,
      ]),
      el("label", {
        className: "field-label",
        text: "Default URI Match Mode",
        attrs: { for: "set-uri-match" },
      }),
      uriMatchSelect,
      el("label", { className: "checkbox-row", attrs: { for: "set-autocopy-totp" } }, [
        autoCopyTotpBox,
        el("span", { text: "Auto-copy TOTP on fill" }),
      ]),
      el("label", { className: "checkbox-row", attrs: { for: "set-autofill-load" } }, [
        autofillLoadBox,
        el("span", { text: "Autofill on page load" }),
      ]),
      el("label", { className: "checkbox-row", attrs: { for: "set-inline-menu" } }, [
        inlineMenuBox,
        el("span", { text: "Show inline autofill menu" }),
      ]),
      el("label", { className: "checkbox-row", attrs: { for: "set-save-logins" } }, [
        saveLoginsBox,
        el("span", { text: "Ask to save new logins" }),
      ]),
    ]),
    el("div", { className: "detail-row" }, [
      el("div", { className: "detail-label", text: "Extension ID (Browser Bridge)" }),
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

  return el("section", { className: "panel" }, children);
}
