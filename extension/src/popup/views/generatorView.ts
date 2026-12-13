import type { PopupController } from "../controller.ts";
import type { PopupState } from "../types.ts";
import { el, icon } from "./dom.ts";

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

  const generating = state.busyAction === "generate";
  const outputBox = el("div", { className: "card generator-output" }, [
    renderGeneratedValue(state.generatedValue),
    el("div", { className: "row-actions" }, [
      el(
        "button",
        {
          type: "button",
          className: "btn",
          attrs: { "aria-label": "Regenerate", title: "Regenerate" },
          disabled: generating,
          onClick: () => {
            if (state.generatorMode === "password") {
              void controller.generatePassword();
            } else {
              void controller.generatePassphrase();
            }
          },
        },
        [icon("refresh")],
      ),
      el(
        "button",
        {
          type: "button",
          className: "btn btn-primary",
          disabled: !state.generatedValue,
          onClick: () => void controller.copyGeneratedValue(),
        },
        [icon("copy"), "Copy"],
      ),
    ]),
  ]);

  const controls =
    state.generatorMode === "password"
      ? renderPasswordControls(state, controller)
      : renderPassphraseControls(state, controller);

  return el("section", { className: "panel" }, [modeTabs, outputBox, controls]);
}

function renderGeneratedValue(value: string): HTMLElement {
  const code = el("code", { id: "generated-value", className: "generated-code mono" });
  if (!value) {
    code.textContent = "Click Regenerate to generate";
    return code;
  }
  let run = "";
  let runClass = "";
  const flush = (): void => {
    if (run) {
      code.appendChild(runClass ? el("span", { className: runClass, text: run }) : document.createTextNode(run));
    }
    run = "";
  };
  for (const ch of Array.from(value)) {
    const cls = /[0-9]/.test(ch) ? "gen-digit" : /[\p{L}\p{M}]/u.test(ch) ? "" : "gen-symbol";
    if (cls !== runClass) {
      flush();
      runClass = cls;
    }
    run += ch;
  }
  flush();
  return code;
}

function renderSlider(
  id: string,
  label: string,
  value: number,
  min: number,
  max: number,
  onCommit: (next: number) => void,
): HTMLElement {
  const slider = el("input", {
    id,
    type: "range",
    className: "slider",
    value: String(value),
    attrs: { min: String(min), max: String(max) },
  });
  const readout = el("span", { id: `${id}-value`, className: "slider-value", text: String(value) });
  slider.addEventListener("input", () => {
    readout.textContent = slider.value;
  });
  slider.addEventListener("change", () => onCommit(Number(slider.value)));
  return el("div", { className: "field" }, [
    el("label", { className: "field-label", text: label, attrs: { for: id } }),
    el("div", { className: "slider-row" }, [slider, readout]),
  ]);
}

function renderSwitchRow(
  id: string,
  label: string,
  checked: boolean,
  onChange: (next: boolean) => void,
): HTMLElement {
  const box = el("input", { id, type: "checkbox", className: "switch", checked });
  box.addEventListener("change", () => onChange(box.checked));
  return el("label", { className: "inline-field", attrs: { for: id } }, [
    el("span", { text: label }),
    box,
  ]);
}

function renderPasswordControls(state: PopupState, controller: PopupController): HTMLElement {
  const opts = state.passwordOptions;
  const regenerate = (): void => void controller.generatePassword();

  const makeToggle = (
    id: string,
    label: string,
    glyphs: string,
    enabled: boolean,
    onChange: (next: boolean) => void,
  ): HTMLElement => {
    const tog = el("button", {
      id,
      type: "button",
      className: enabled ? "tog on" : "tog",
      text: glyphs,
      attrs: { "aria-pressed": String(enabled), "aria-label": label, title: label },
    });
    tog.addEventListener("click", () => {
      const next = tog.getAttribute("aria-pressed") !== "true";
      tog.setAttribute("aria-pressed", String(next));
      tog.classList.toggle("on", next);
      onChange(next);
      regenerate();
    });
    return tog;
  };

  return el("div", { className: "form-stack" }, [
    renderSlider("gen-length", "Length", opts.length, 6, 128, (next) => {
      controller.updatePasswordOptions({ length: Math.max(6, Math.min(128, next || 20)) });
      regenerate();
    }),
    el("div", { className: "toggles" }, [
      makeToggle("gen-upper", "Uppercase (A-Z)", "A-Z", opts.uppercase.enabled, (enabled) => {
        controller.updatePasswordOptions({ uppercase: { enabled } });
      }),
      makeToggle("gen-lower", "Lowercase (a-z)", "a-z", opts.lowercase.enabled, (enabled) => {
        controller.updatePasswordOptions({ lowercase: { enabled } });
      }),
      makeToggle("gen-digits", "Digits (0-9)", "0-9", opts.digits.enabled, (enabled) => {
        controller.updatePasswordOptions({ digits: { enabled } });
      }),
      makeToggle("gen-symbols", "Symbols (!@#$)", "!@#", opts.symbols.enabled, (enabled) => {
        controller.updatePasswordOptions({ symbols: { enabled } });
      }),
    ]),
    renderSwitchRow(
      "gen-ambiguous",
      "Exclude ambiguous (0O1lI)",
      opts.excludeAmbiguous,
      (excludeAmbiguous) => {
        controller.updatePasswordOptions({ excludeAmbiguous });
        regenerate();
      },
    ),
  ]);
}

function renderPassphraseControls(state: PopupState, controller: PopupController): HTMLElement {
  const opts = state.passphraseOptions;
  const regenerate = (): void => void controller.generatePassphrase();

  const sepInput = el("input", {
    id: "gen-separator",
    type: "text",
    className: "input input-sm mono",
    value: opts.separator,
    attrs: { maxlength: "4" },
  });
  sepInput.addEventListener("change", () => {
    controller.updatePassphraseOptions({ separator: sepInput.value });
    regenerate();
  });

  return el("div", { className: "form-stack" }, [
    renderSlider("gen-words", "Word count", opts.wordCount, 3, 20, (next) => {
      controller.updatePassphraseOptions({ wordCount: Math.max(3, Math.min(20, next || 6)) });
      regenerate();
    }),
    el("div", { className: "inline-field" }, [
      el("label", { className: "field-label", text: "Separator", attrs: { for: "gen-separator" } }),
      sepInput,
    ]),
    renderSwitchRow("gen-capitalize", "Capitalize words", opts.capitalize, (capitalize) => {
      controller.updatePassphraseOptions({ capitalize });
      regenerate();
    }),
    renderSwitchRow("gen-include-number", "Include number", opts.includeNumber, (includeNumber) => {
      controller.updatePassphraseOptions({ includeNumber });
      regenerate();
    }),
  ]);
}
