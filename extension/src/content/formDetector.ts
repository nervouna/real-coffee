import { cardFieldKind } from "./cardFields.ts";
import { isOwnUiElement } from "./shadowUi.ts";

export type DetectedFieldKind = "username" | "password" | "totp";
export type DetectedFormKind = "login" | "usernameStep" | "totpStep" | "passwordChange";

export interface DetectedForm {
  form: HTMLFormElement | null;
  usernameField: HTMLInputElement | null;
  passwordField: HTMLInputElement | null;
  newPasswordField: HTMLInputElement | null;
  totpField: HTMLInputElement | null;
  allFields: HTMLInputElement[];
  kind: DetectedFormKind;
}

const IGNORED_INPUT_TYPES = new Set([
  "hidden",
  "submit",
  "button",
  "reset",
  "checkbox",
  "radio",
  "file",
  "image",
  "range",
  "color",
  "date",
  "datetime-local",
  "month",
  "time",
  "week",
]);

const SEARCH_TEXT_RE = /\b(search|query|filter|keyword)\b/i;
const TOTP_TEXT_RE =
  /\b(totp|otp|2fa|mfa|two.?factor|verification.?code|auth.?code|passcode|pin.?code|one.?time.?(?:code|pass(?:word|code)?|pin))\b/i;
const USERNAME_TEXT_RE =
  /\b(user(?:name|id|_name|_id)?|e-?mail|login(?:_?id)?|account|identifier|sign.?in|handle)\b/i;
const CAPTCHA_TEXT_RE = /\b(captcha|recaptcha|turnstile|hcaptcha)\b/i;

function separatorFolded(text: string): string {
  return text.replace(/_/g, " ");
}

function usernameWordFollowsCode(identifier: string): boolean {
  const folded = separatorFolded(identifier);
  const codeWords = new RegExp(TOTP_TEXT_RE.source, "gi");
  let codeEnd = -1;
  for (const match of folded.matchAll(codeWords)) {
    codeEnd = match.index + match[0].length;
  }
  return codeEnd >= 0 && USERNAME_TEXT_RE.test(folded.slice(codeEnd));
}

function matchesTotpText(input: HTMLInputElement, meta: string): boolean {
  if (TOTP_TEXT_RE.test(meta)) {
    return true;
  }
  if (!TOTP_TEXT_RE.test(separatorFolded(meta))) {
    return false;
  }
  return !(
    usernameWordFollowsCode(input.getAttribute("name") ?? "") ||
    usernameWordFollowsCode(input.id ?? "")
  );
}

function inputMetadataText(input: HTMLInputElement): string {
  const parts = [
    input.getAttribute("name") ?? "",
    input.id ?? "",
    input.getAttribute("placeholder") ?? "",
    input.getAttribute("aria-label") ?? "",
  ];
  return parts.join(" ").trim();
}

function autocompleteTokens(input: HTMLInputElement): string[] {
  const raw = input.getAttribute("autocomplete") ?? "";
  return raw
    .toLowerCase()
    .split(/\s+/)
    .map((t) => t.trim())
    .filter(Boolean);
}

export function isElementVisible(el: Element): boolean {
  if (isOwnUiElement(el)) {
    return false;
  }

  let cur: Element | null = el;
  while (cur) {
    const htmlCur = cur as HTMLElement;
    if (htmlCur.hidden || cur.hasAttribute("hidden")) {
      return false;
    }
    if (cur.getAttribute("aria-hidden") === "true") {
      return false;
    }
    if (htmlCur.style?.display === "none" || htmlCur.style?.visibility === "hidden") {
      return false;
    }
    if (typeof getComputedStyle === "function") {
      const computed = getComputedStyle(cur);
      if (
        computed.display === "none" ||
        computed.visibility === "hidden" ||
        computed.opacity === "0"
      ) {
        return false;
      }
    }
    cur = cur.parentElement;
  }

  if (typeof el.getBoundingClientRect === "function") {
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) {
      return false;
    }
  }

  return true;
}

export function isSearchInput(input: HTMLInputElement): boolean {
  const type = (input.getAttribute("type") ?? input.type ?? "text").toLowerCase();
  if (type === "search") {
    return true;
  }

  const role = (input.getAttribute("role") ?? "").toLowerCase();
  if (role === "searchbox" || role === "search") {
    return true;
  }

  if (input.closest?.('[role="search"]')) {
    return true;
  }

  if (input.form?.getAttribute("role")?.toLowerCase() === "search") {
    return true;
  }

  const inputMode = (input.getAttribute("inputmode") ?? "").toLowerCase();
  const enterKeyHint = (input.getAttribute("enterkeyhint") ?? "").toLowerCase();
  if (inputMode === "search" || enterKeyHint === "search") {
    return true;
  }

  const tokens = autocompleteTokens(input);
  if (tokens.includes("search")) {
    return true;
  }

  const meta = inputMetadataText(input);
  if (SEARCH_TEXT_RE.test(separatorFolded(meta))) {
    return true;
  }

  const name = (input.getAttribute("name") ?? "").toLowerCase();
  if ((name === "q" || name === "s") && type !== "email" && !tokens.includes("username")) {
    return true;
  }

  return false;
}

export function classifyInputField(
  input: HTMLInputElement,
  formHasPassword = false,
): DetectedFieldKind | null {
  if (input.disabled || input.readOnly) {
    return null;
  }
  if (!isElementVisible(input)) {
    return null;
  }

  const type = (input.getAttribute("type") ?? input.type ?? "text").toLowerCase();
  if (IGNORED_INPUT_TYPES.has(type) || cardFieldKind(input)) {
    return null;
  }
  if (isSearchInput(input)) {
    return null;
  }

  const meta = inputMetadataText(input);
  if (CAPTCHA_TEXT_RE.test(separatorFolded(meta))) {
    return null;
  }

  const tokens = autocompleteTokens(input);

  if (tokens.includes("one-time-code")) {
    return "totp";
  }

  if (
    type === "password" ||
    tokens.includes("current-password") ||
    tokens.includes("new-password")
  ) {
    return "password";
  }

  if (matchesTotpText(input, meta)) {
    return "totp";
  }

  if (type === "email" || tokens.includes("username") || tokens.includes("email")) {
    return "username";
  }

  if (type === "text" || type === "tel" || type === "") {
    if (USERNAME_TEXT_RE.test(meta)) {
      return "username";
    }
    if (formHasPassword) {
      return "username";
    }
  }

  return null;
}

function isPasswordCandidate(input: HTMLInputElement): boolean {
  if (input.disabled || input.readOnly || !isElementVisible(input)) {
    return false;
  }
  const type = (input.getAttribute("type") ?? input.type ?? "text").toLowerCase();
  const tokens = autocompleteTokens(input);
  const password = type === "password" || tokens.includes("current-password") || tokens.includes("new-password");
  return password && !cardFieldKind(input);
}

function findFormlessGroupKey(input: HTMLInputElement): Element {
  let current: Element = input.parentElement ?? input;
  for (let depth = 0; depth < 3; depth += 1) {
    const parent = current.parentElement;
    if (!parent || parent.tagName === "BODY" || parent.tagName === "HTML") {
      break;
    }
    const nestedInputs = Array.from(parent.querySelectorAll("input")) as HTMLInputElement[];
    const passwordCount = nestedInputs.filter((el) => isPasswordCandidate(el)).length;
    if (passwordCount > 1 || nestedInputs.length > 6) {
      break;
    }
    current = parent;
  }
  return current;
}

function buildDetectedForm(
  form: HTMLFormElement | null,
  inputs: HTMLInputElement[],
): DetectedForm | null {
  const hasPassword = inputs.some((input) => isPasswordCandidate(input));

  let usernameField: HTMLInputElement | null = null;
  let passwordField: HTMLInputElement | null = null;
  let newPasswordField: HTMLInputElement | null = null;
  let totpField: HTMLInputElement | null = null;
  const allFields: HTMLInputElement[] = [];

  for (const input of inputs) {
    const kind = classifyInputField(input, hasPassword);
    if (!kind) {
      continue;
    }
    allFields.push(input);
    if (kind === "username" && !usernameField) {
      usernameField = input;
    } else if (kind === "password") {
      const tokens = autocompleteTokens(input);
      if (tokens.includes("new-password")) {
        if (!newPasswordField) {
          newPasswordField = input;
        }
        if (!passwordField) {
          passwordField = input;
        }
      } else if (!passwordField) {
        passwordField = input;
      }
    } else if (kind === "totp" && !totpField) {
      totpField = input;
    }
  }

  if (!usernameField && !passwordField && !totpField) {
    return null;
  }

  let kind: DetectedFormKind;
  if (newPasswordField && (!passwordField || passwordField === newPasswordField)) {
    kind = "passwordChange";
  } else if (passwordField) {
    kind = "login";
  } else if (totpField) {
    kind = "totpStep";
  } else {
    kind = "usernameStep";
  }

  return {
    form,
    usernameField,
    passwordField,
    newPasswordField,
    totpField,
    allFields,
    kind,
  };
}

export function detectForms(root: Document | Element): DetectedForm[] {
  const rawInputs = Array.from(root.querySelectorAll("input")) as HTMLInputElement[];
  const groups = new Map<Element, { form: HTMLFormElement | null; inputs: HTMLInputElement[] }>();

  for (const input of rawInputs) {
    if (isOwnUiElement(input)) {
      continue;
    }
    const form = input.form ?? null;
    const key = form ?? findFormlessGroupKey(input);
    const existing = groups.get(key);
    if (existing) {
      existing.inputs.push(input);
    } else {
      groups.set(key, { form, inputs: [input] });
    }
  }

  const detected: DetectedForm[] = [];
  for (const group of groups.values()) {
    const built = buildDetectedForm(group.form, group.inputs);
    if (built) {
      detected.push(built);
    }
  }

  return detected;
}

export function findFormForInput(
  input: HTMLInputElement,
  forms: DetectedForm[],
): DetectedForm | null {
  for (const form of forms) {
    if (form.allFields.includes(input)) {
      return form;
    }
  }
  return null;
}

export interface FormObserverHandle {
  disconnect(): void;
  trigger(): void;
}

export function observeForms(
  target: Node,
  onChange: () => void,
  debounceMs = 150,
): FormObserverHandle {
  let timer: ReturnType<typeof setTimeout> | null = null;
  let disconnected = false;

  const schedule = (): void => {
    if (disconnected) {
      return;
    }
    if (timer !== null) {
      clearTimeout(timer);
    }
    timer = setTimeout(() => {
      timer = null;
      if (!disconnected) {
        onChange();
      }
    }, debounceMs);
    if (typeof timer === "object" && timer !== null && "unref" in timer) {
      (timer as { unref?: () => void }).unref?.();
    }
  };

  if (typeof MutationObserver !== "function") {
    return {
      disconnect() {
        disconnected = true;
        if (timer !== null) {
          clearTimeout(timer);
          timer = null;
        }
      },
      trigger() {
        if (!disconnected) {
          onChange();
        }
      },
    };
  }

  const observer = new MutationObserver((mutations) => {
    const relevant = mutations.some((mutation) => !isOwnUiElement(mutation.target));
    if (relevant) {
      schedule();
    }
  });

  observer.observe(target, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["type", "style", "hidden", "disabled", "readonly", "autocomplete", "aria-hidden"],
  });

  return {
    disconnect() {
      disconnected = true;
      observer.disconnect();
      if (timer !== null) {
        clearTimeout(timer);
        timer = null;
      }
    },
    trigger() {
      if (!disconnected) {
        onChange();
      }
    },
  };
}
