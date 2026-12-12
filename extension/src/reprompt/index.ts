import { CEREMONY_ID_PARAM } from "../background/repromptVerification.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../shared/messages.ts";

export type RepromptSubmitRequest = Extract<
  RuntimeRequest,
  { type: "vault:submitRepromptVerification" }
>;

export type RepromptSubmitResponse = RuntimeResponseFor<"vault:submitRepromptVerification">;

export interface RepromptPageDeps {
  search: string;
  send: (request: RepromptSubmitRequest) => Promise<RepromptSubmitResponse>;
  closeWindow: () => void;
}

export type RepromptPagePhase = "ready" | "submitting" | "verified" | "inactive" | "cancelled";

export interface RepromptPageState {
  phase: RepromptPagePhase;
  message: string;
}

export interface RepromptPageController {
  getState(): RepromptPageState;
}

const WRONG_PASSWORD_MESSAGE = "Wrong master password. Try again.";
const INACTIVE_MESSAGE = "This request is no longer active. You can close this window.";
const VERIFIED_MESSAGE = "Confirmed.";

function ceremonyIdFrom(search: string): string | null {
  const value = new URLSearchParams(search).get(CEREMONY_ID_PARAM);
  return value ? value : null;
}

function isVerified(response: unknown): boolean {
  if (!response || typeof response !== "object") {
    return false;
  }
  const typed = response as { ok?: unknown; result?: { verified?: unknown } };
  return typed.ok === true && typed.result?.verified === true;
}

function isAuthFailed(response: unknown): boolean {
  if (!response || typeof response !== "object") {
    return false;
  }
  const typed = response as { ok?: unknown; error?: { code?: unknown } };
  return typed.ok === false && typed.error?.code === "authFailed";
}

export function mountRepromptPage(
  root: HTMLElement,
  deps: RepromptPageDeps,
): RepromptPageController {
  const doc = root.ownerDocument;
  const ceremonyId = ceremonyIdFrom(deps.search);
  const state: RepromptPageState = { phase: "ready", message: "" };

  const form = doc.createElement("form");
  form.id = "reprompt-form";
  form.className = "reprompt-form";

  const heading = doc.createElement("h1");
  heading.textContent = "Confirm your master password";

  const label = doc.createElement("label");
  label.setAttribute("for", "reprompt-password");
  label.textContent = "Master password";

  const field = doc.createElement("input");
  field.id = "reprompt-password";
  field.type = "password";
  field.autocomplete = "current-password";

  const message = doc.createElement("p");
  message.id = "reprompt-message";
  message.className = "reprompt-message";
  message.setAttribute("role", "status");
  message.setAttribute("aria-live", "polite");

  const confirmButton = doc.createElement("button");
  confirmButton.id = "reprompt-confirm";
  confirmButton.type = "submit";
  confirmButton.className = "primary";
  confirmButton.textContent = "Confirm";

  const cancelButton = doc.createElement("button");
  cancelButton.id = "reprompt-cancel";
  cancelButton.type = "button";
  cancelButton.textContent = "Cancel";

  const actions = doc.createElement("div");
  actions.className = "reprompt-actions";
  actions.appendChild(cancelButton);
  actions.appendChild(confirmButton);

  for (const child of [heading, label, field, message, actions]) {
    form.appendChild(child);
  }
  root.replaceChildren(form);

  const render = (): void => {
    const editable = state.phase === "ready";
    field.disabled = !editable;
    confirmButton.disabled = !editable;
    message.textContent = state.message;
    message.classList.toggle(
      "reprompt-message-error",
      state.phase !== "verified" && state.message !== "",
    );
  };

  const finish = (phase: RepromptPagePhase, text: string): void => {
    field.value = "";
    state.phase = phase;
    state.message = text;
    render();
  };

  const submit = async (id: string, masterPassword: string): Promise<void> => {
    let response: unknown;
    try {
      response = await deps.send({
        type: "vault:submitRepromptVerification",
        ceremonyId: id,
        masterPassword,
      });
    } catch {
      response = undefined;
    }
    if (state.phase !== "submitting") {
      return;
    }
    if (isVerified(response)) {
      finish("verified", VERIFIED_MESSAGE);
      return;
    }
    if (isAuthFailed(response)) {
      finish("ready", WRONG_PASSWORD_MESSAGE);
      field.focus();
      return;
    }
    finish("inactive", INACTIVE_MESSAGE);
  };

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    if (state.phase !== "ready" || !ceremonyId) {
      return;
    }
    const masterPassword = field.value;
    field.value = "";
    if (!masterPassword) {
      field.focus();
      return;
    }
    state.phase = "submitting";
    state.message = "";
    render();
    void submit(ceremonyId, masterPassword);
  });

  cancelButton.addEventListener("click", () => {
    finish("cancelled", "");
    deps.closeWindow();
  });

  if (ceremonyId) {
    render();
  } else {
    finish("inactive", INACTIVE_MESSAGE);
  }

  return {
    getState: () => ({ ...state }),
  };
}

if (typeof document !== "undefined" && typeof chrome !== "undefined" && chrome.runtime?.id) {
  const appRoot = document.getElementById("app");
  if (appRoot) {
    mountRepromptPage(appRoot, {
      search: window.location.search,
      send: async (request) =>
        (await chrome.runtime.sendMessage(request)) as RepromptSubmitResponse,
      closeWindow: () => {
        window.close();
      },
    });
    document.getElementById("reprompt-password")?.focus();
  }
}
