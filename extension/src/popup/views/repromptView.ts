import type { PopupController } from "../controller.ts";
import type { PopupState } from "../types.ts";
import { el } from "./dom.ts";

export function renderRepromptView(state: PopupState, controller: PopupController): HTMLElement {
  const prompt = state.reprompt!;
  const passwordInput = el("input", {
    id: "reprompt-master-password",
    type: "password",
    className: "input mono",
    placeholder: "Master password",
    disabled: prompt.busy,
    attrs: { autocomplete: "current-password", required: "true" },
  });

  const form = el("form", { className: "form-stack" }, [
    el("h2", { className: "panel-title", text: `Master password for ${prompt.itemName}` }),
    el("label", {
      className: "field-label",
      text: "Master Password",
      attrs: { for: "reprompt-master-password" },
    }),
    passwordInput,
    prompt.error
      ? el("p", { className: "notice notice-error", text: prompt.error, attrs: { role: "alert" } })
      : null,
    el("div", { className: "row-actions" }, [
      el("button", {
        type: "button",
        className: "btn",
        text: "Cancel",
        disabled: prompt.busy,
        onClick: () => controller.cancelReprompt(),
      }),
      el("button", {
        type: "submit",
        className: "btn btn-primary",
        text: prompt.busy ? "Verifying..." : "Continue",
        disabled: prompt.busy,
      }),
    ]),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.submitReprompt(passwordInput.value);
  });

  return el("section", { className: "panel" }, [form]);
}
