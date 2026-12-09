import type { PopupController } from "../controller.ts";
import { twoFactorProviderLabel } from "../format.ts";
import { AUTHENTICATOR_PROVIDER, normalizeTotpCode } from "../totpCode.ts";
import type { PopupState } from "../types.ts";
import { el } from "./dom.ts";

export function renderAuthView(state: PopupState, controller: PopupController): HTMLElement {
  const status = state.status;
  if (!status) {
    return el("section", { className: "panel" }, [
      el("p", { className: "muted", text: "Unable to load vault status." }),
      el("button", {
        type: "button",
        className: "btn btn-primary",
        text: "Retry",
        onClick: () => void controller.initialize(),
      }),
    ]);
  }

  if (status.status === "locked") {
    return renderLockedView(state, controller);
  }
  return renderSignedOutView(state, controller);
}

function renderLockedView(state: PopupState, controller: PopupController): HTMLElement {
  const status = state.status!;
  const children: HTMLElement[] = [
    el("h2", { className: "panel-title", text: "Vault Locked" }),
    el("p", {
      className: "muted",
      text:
        status.transport === "native"
          ? "Unlock via Real Coffee desktop bridge with Touch ID or your Master Password."
          : "Enter your Master Password to unlock the cached standalone vault.",
    }),
  ];

  if (status.transport === "native" && status.canUnlockWithBiometrics) {
    children.push(
      el("div", { className: "stack-sm" }, [
        el("button", {
          type: "button",
          className: "btn btn-primary btn-block",
          text:
            state.busyAction === "biometrics"
              ? "Waiting for Touch ID..."
              : "Unlock with Touch ID",
          disabled: state.busyAction === "biometrics",
          onClick: () => void controller.unlockWithBiometrics(),
        }),
      ]),
    );
  }

  const passwordInput = el("input", {
    id: "unlock-master-password",
    type: "password",
    className: "input",
    placeholder: "Master Password",
    attrs: { autocomplete: "current-password", required: "true" },
  });

  const form = el("form", { className: "form-stack" }, [
    el("label", { className: "field-label", text: "Master Password", attrs: { for: "unlock-master-password" } }),
    passwordInput,
    el("div", { className: "row-actions" }, [
      el("button", {
        type: "submit",
        className: status.transport === "native" ? "btn btn-block" : "btn btn-primary btn-block",
        text:
          state.busyAction === "unlockPassword"
            ? "Unlocking..."
            : status.transport === "native"
              ? "Unlock with Master Password"
              : "Unlock Vault",
        disabled: state.busyAction === "unlockPassword",
      }),
    ]),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.unlockWithPassword(passwordInput.value);
  });

  children.push(form);

  if (status.transport === "wasm") {
    children.push(
      el("div", { className: "row-actions" }, [
        el("button", {
          type: "button",
          className: "btn btn-ghost btn-sm",
          text: "Sign Out",
          onClick: () => void controller.signOut(),
        }),
      ]),
    );
  }

  return el("section", { className: "panel" }, children);
}

function renderSignedOutView(state: PopupState, controller: PopupController): HTMLElement {
  const status = state.status!;

  if (status.transport === "native" && state.settings.transportPreference === "native") {
    return el("section", { className: "panel" }, [
      el("h2", { className: "panel-title", text: "Desktop Bridge Signed Out" }),
      el("p", {
        className: "muted",
        text: "Sign in inside RealCoffee.app on your Mac, or switch to Standalone WASM to sign in directly from the extension.",
      }),
      el("div", { className: "stack-sm" }, [
        el("button", {
          type: "button",
          className: "btn btn-primary btn-block",
          text: "Switch to Standalone WASM",
          onClick: () => void controller.updateSettings({ transportPreference: "wasm" }),
        }),
        el("button", {
          type: "button",
          className: "btn btn-block",
          text: "Refresh Bridge Status",
          onClick: () => void controller.refreshStatus(),
        }),
      ]),
    ]);
  }

  if (state.authStep === "twoFactor" && state.twoFactorChallenge) {
    return renderTwoFactorView(state, controller);
  }

  const serverInput = el("input", {
    id: "signin-server",
    type: "url",
    className: "input",
    value: state.pendingSignIn?.baseUrl ?? state.settings.serverUrl,
    placeholder: "https://vault.bitwarden.com",
    attrs: { required: "true" },
  });
  const emailInput = el("input", {
    id: "signin-email",
    type: "email",
    className: "input",
    value: state.pendingSignIn?.email ?? "",
    placeholder: "name@example.com",
    attrs: { autocomplete: "email", required: "true" },
  });
  const passwordInput = el("input", {
    id: "signin-password",
    type: "password",
    className: "input",
    placeholder: "Master Password",
    attrs: { autocomplete: "current-password", required: "true" },
  });

  const form = el("form", { className: "form-stack" }, [
    el("label", { className: "field-label", text: "Server URL", attrs: { for: "signin-server" } }),
    serverInput,
    el("label", { className: "field-label", text: "Email", attrs: { for: "signin-email" } }),
    emailInput,
    el("label", { className: "field-label", text: "Master Password", attrs: { for: "signin-password" } }),
    passwordInput,
    el("button", {
      type: "submit",
      className: "btn btn-primary btn-block",
      text: state.busyAction === "signIn" ? "Signing in..." : "Sign In",
      disabled: state.busyAction === "signIn",
    }),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.signIn({
      baseUrl: serverInput.value,
      email: emailInput.value,
      masterPassword: passwordInput.value,
    });
  });

  const children: HTMLElement[] = [
    el("h2", { className: "panel-title", text: "Sign In" }),
  ];

  if (status.nativeAvailable) {
    children.push(
      el("p", {
        className: "info-box",
        text: "Desktop Bridge is signed out. You can sign in directly below using Standalone WASM.",
      }),
    );
  }

  children.push(form);
  return el("section", { className: "panel" }, children);
}

function renderTwoFactorView(state: PopupState, controller: PopupController): HTMLElement {
  const challenge = state.twoFactorChallenge!;
  const providers = challenge.providers.length > 0 ? challenge.providers : [0];
  const defaultProvider = challenge.supportsTotp ? 0 : (providers[0] ?? 0);

  const providerSelect = el(
    "select",
    { id: "twofa-provider", className: "input" },
    providers.map((provider) => {
      const opt = el("option", {
        value: String(provider),
        text: twoFactorProviderLabel(provider),
      });
      if (provider === defaultProvider) {
        opt.selected = true;
      }
      return opt;
    }),
  );

  const codeInput = el("input", {
    id: "twofa-code",
    type: "text",
    className: "input mono",
    placeholder: "6-digit verification code",
    attrs: {
      inputmode: "numeric",
      autocomplete: "one-time-code",
      required: "true",
    },
  });

  const rememberCheckbox = el("input", {
    id: "twofa-remember",
    type: "checkbox",
    checked: false,
  });

  const form = el("form", { className: "form-stack" }, [
    el("h2", { className: "panel-title", text: "Two-Factor Authentication" }),
    el("p", {
      className: "muted",
      text:
        challenge.errorDescription ??
        "Enter the verification code from your authenticator app.",
    }),
    el("label", { className: "field-label", text: "Method", attrs: { for: "twofa-provider" } }),
    providerSelect,
    el("label", { className: "field-label", text: "Verification Code", attrs: { for: "twofa-code" } }),
    codeInput,
    el("label", { className: "checkbox-row", attrs: { for: "twofa-remember" } }, [
      rememberCheckbox,
      el("span", { text: "Remember this device" }),
    ]),
    el("div", { className: "row-actions" }, [
      el("button", {
        type: "button",
        className: "btn",
        text: "Back",
        onClick: () => controller.cancelTwoFactor(),
      }),
      el("button", {
        type: "submit",
        className: "btn btn-primary",
        text: state.busyAction === "signIn" ? "Verifying..." : "Verify",
        disabled: state.busyAction === "signIn",
      }),
    ]),
  ]);

  const isAuthenticatorApp = (): boolean => providerSelect.value === AUTHENTICATOR_PROVIDER;

  codeInput.addEventListener("input", () => {
    if (!isAuthenticatorApp()) {
      return;
    }
    const normalized = normalizeTotpCode(codeInput.value);
    if (normalized !== codeInput.value) {
      codeInput.value = normalized;
    }
  });

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.submitTwoFactor({
      provider: Number(providerSelect.value),
      token: isAuthenticatorApp() ? normalizeTotpCode(codeInput.value) : codeInput.value,
      remember: rememberCheckbox.checked,
    });
  });

  return el("section", { className: "panel" }, [form]);
}
