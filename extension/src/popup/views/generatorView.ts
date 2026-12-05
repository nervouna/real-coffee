import type { PopupController } from "../controller.ts";
import type { PopupState } from "../types.ts";
import { el } from "./dom.ts";

export function renderGeneratorView(state: PopupState, controller: PopupController): HTMLElement {
  const modeTabs = el("div", { className: "segmented" }, [
    el("button", {
      type: "button",
      className: state.generatorMode === "password" ? "seg-btn is-active" : "seg-btn",
      text: "Password",
      onClick: () => {
        controller.setGeneratorMode("password");
        void controller.generatePassword();
      },
    }),
    el("button", {
      type: "button",
      className: state.generatorMode === "passphrase" ? "seg-btn is-active" : "seg-btn",
      text: "EFF Passphrase",
      onClick: () => {
        controller.setGeneratorMode("passphrase");
        void controller.generatePassphrase();
      },
    }),
  ]);

  const outputBox = el("div", { className: "generator-output" }, [
    el("code", {
      id: "generated-value",
      className: "generated-code mono",
      text: state.generatedValue || "Click Regenerate to generate",
    }),
    el("div", { className: "row-actions" }, [
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: state.busyAction === "generate" ? "Generating..." : "Regenerate",
        disabled: state.busyAction === "generate",
        onClick: () => {
          if (state.generatorMode === "password") {
            void controller.generatePassword();
          } else {
            void controller.generatePassphrase();
          }
        },
      }),
      el("button", {
        type: "button",
        className: "btn btn-primary btn-sm",
        text: "Copy",
        disabled: !state.generatedValue,
        onClick: () => void controller.copyGeneratedValue(),
      }),
    ]),
  ]);

  const controls =
    state.generatorMode === "password"
      ? renderPasswordControls(state, controller)
      : renderPassphraseControls(state, controller);

  return el("section", { className: "panel" }, [modeTabs, outputBox, controls]);
}

function renderPasswordControls(state: PopupState, controller: PopupController): HTMLElement {
  const opts = state.passwordOptions;
  const lengthInput = el("input", {
    id: "gen-length",
    type: "number",
    className: "input input-sm",
    value: String(opts.length),
    attrs: { min: "6", max: "128" },
  });
  lengthInput.addEventListener("change", () => {
    const parsed = Math.max(6, Math.min(128, Number(lengthInput.value) || 20));
    controller.updatePasswordOptions({ length: parsed });
    void controller.generatePassword();
  });

  const makeToggle = (
    id: string,
    label: string,
    checked: boolean,
    onChange: (next: boolean) => void,
  ): HTMLElement => {
    const box = el("input", { id, type: "checkbox", checked });
    box.addEventListener("change", () => {
      onChange(box.checked);
      void controller.generatePassword();
    });
    return el("label", { className: "checkbox-row", attrs: { for: id } }, [
      box,
      el("span", { text: label }),
    ]);
  };

  return el("div", { className: "form-stack" }, [
    el("div", { className: "inline-field" }, [
      el("label", { className: "field-label", text: "Length", attrs: { for: "gen-length" } }),
      lengthInput,
    ]),
    makeToggle("gen-upper", "Uppercase (A-Z)", opts.uppercase.enabled, (enabled) => {
      controller.updatePasswordOptions({ uppercase: { enabled } });
    }),
    makeToggle("gen-lower", "Lowercase (a-z)", opts.lowercase.enabled, (enabled) => {
      controller.updatePasswordOptions({ lowercase: { enabled } });
    }),
    makeToggle("gen-digits", "Digits (0-9)", opts.digits.enabled, (enabled) => {
      controller.updatePasswordOptions({ digits: { enabled } });
    }),
    makeToggle("gen-symbols", "Symbols (!@#$)", opts.symbols.enabled, (enabled) => {
      controller.updatePasswordOptions({ symbols: { enabled } });
    }),
    makeToggle("gen-ambiguous", "Exclude ambiguous (0O1lI)", opts.excludeAmbiguous, (excludeAmbiguous) => {
      controller.updatePasswordOptions({ excludeAmbiguous });
    }),
  ]);
}

function renderPassphraseControls(state: PopupState, controller: PopupController): HTMLElement {
  const opts = state.passphraseOptions;
  const countInput = el("input", {
    id: "gen-words",
    type: "number",
    className: "input input-sm",
    value: String(opts.wordCount),
    attrs: { min: "3", max: "20" },
  });
  countInput.addEventListener("change", () => {
    const parsed = Math.max(3, Math.min(20, Number(countInput.value) || 6));
    controller.updatePassphraseOptions({ wordCount: parsed });
    void controller.generatePassphrase();
  });

  const sepInput = el("input", {
    id: "gen-separator",
    type: "text",
    className: "input input-sm mono",
    value: opts.separator,
    attrs: { maxlength: "4" },
  });
  sepInput.addEventListener("change", () => {
    controller.updatePassphraseOptions({ separator: sepInput.value });
    void controller.generatePassphrase();
  });

  const capBox = el("input", {
    id: "gen-capitalize",
    type: "checkbox",
    checked: opts.capitalize,
  });
  capBox.addEventListener("change", () => {
    controller.updatePassphraseOptions({ capitalize: capBox.checked });
    void controller.generatePassphrase();
  });

  const numBox = el("input", {
    id: "gen-include-number",
    type: "checkbox",
    checked: opts.includeNumber,
  });
  numBox.addEventListener("change", () => {
    controller.updatePassphraseOptions({ includeNumber: numBox.checked });
    void controller.generatePassphrase();
  });

  return el("div", { className: "form-stack" }, [
    el("div", { className: "inline-field" }, [
      el("label", { className: "field-label", text: "Word count", attrs: { for: "gen-words" } }),
      countInput,
    ]),
    el("div", { className: "inline-field" }, [
      el("label", { className: "field-label", text: "Separator", attrs: { for: "gen-separator" } }),
      sepInput,
    ]),
    el("label", { className: "checkbox-row", attrs: { for: "gen-capitalize" } }, [
      capBox,
      el("span", { text: "Capitalize words" }),
    ]),
    el("label", { className: "checkbox-row", attrs: { for: "gen-include-number" } }, [
      numBox,
      el("span", { text: "Include number" }),
    ]),
  ]);
}
