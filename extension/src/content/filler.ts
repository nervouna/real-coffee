import type { RuntimeRequest, RuntimeResponseFor } from "../shared/messages.ts";
import type { VaultItem } from "../shared/types.ts";
import type { DetectedForm } from "./formDetector.ts";
import type { ShadowToast } from "./shadowUi.ts";

export type RuntimeSender = <K extends RuntimeRequest["type"]>(
  request: Extract<RuntimeRequest, { type: K }>,
) => Promise<RuntimeResponseFor<K>>;

export interface FillCredentialsInput {
  form: DetectedForm | null;
  focusedInput?: HTMLInputElement | null;
  username?: string | null;
  password?: string | null;
  totp?: string | null;
}

export interface FillCredentialsResult {
  filledUsername: boolean;
  filledPassword: boolean;
  filledTotp: boolean;
}

export interface FillVaultItemResult extends FillCredentialsResult {
  copiedTotp: boolean;
}

interface ValueTrackerLike {
  setValue?: (value: string) => void;
}

type ValueControl = HTMLInputElement | HTMLSelectElement;

function resolveNativeInputValueSetter(input: ValueControl): ((v: string) => void) | undefined {
  const docWin = (input.ownerDocument as (Document & { defaultView?: Window | null }) | null)
    ?.defaultView;
  const proto = input.tagName === "SELECT"
    ? (docWin?.HTMLSelectElement ?? globalThis.HTMLSelectElement)?.prototype
    : (docWin?.HTMLInputElement ?? globalThis.HTMLInputElement)?.prototype;
  if (!proto) {
    return undefined;
  }
  const descriptor = Object.getOwnPropertyDescriptor(proto, "value");
  return descriptor?.set;
}

export function setNativeInputValue(input: ValueControl, value: string): void {
  const previous = input.value;
  const setter = resolveNativeInputValueSetter(input);
  if (setter) {
    setter.call(input, value);
  } else {
    input.value = value;
  }

  const tracker = (input as ValueControl & { _valueTracker?: ValueTrackerLike })._valueTracker;
  if (tracker && typeof tracker.setValue === "function") {
    tracker.setValue(previous);
  }

  input.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
  input.dispatchEvent(new Event("change", { bubbles: true }));
  input.dispatchEvent(new Event("blur", { bubbles: true }));
}

function resolveFieldTarget(
  form: DetectedForm | null,
  focusedInput: HTMLInputElement | null | undefined,
  kind: "username" | "password" | "totp",
): HTMLInputElement | null {
  if (form) {
    if (kind === "username") {
      return form.usernameField;
    }
    if (kind === "password") {
      return form.passwordField;
    }
    return form.totpField;
  }
  if (!focusedInput) {
    return null;
  }
  const type = (focusedInput.getAttribute("type") ?? focusedInput.type ?? "text").toLowerCase();
  if (kind === "password" && type === "password") {
    return focusedInput;
  }
  if (kind === "username" && type !== "password") {
    return focusedInput;
  }
  return null;
}

export function fillCredentials(input: FillCredentialsInput): FillCredentialsResult {
  let filledUsername = false;
  let filledPassword = false;
  let filledTotp = false;

  const usernameField = resolveFieldTarget(input.form, input.focusedInput, "username");
  if (usernameField && typeof input.username === "string" && input.username.length > 0) {
    setNativeInputValue(usernameField, input.username);
    filledUsername = true;
  }

  const passwordField = resolveFieldTarget(input.form, input.focusedInput, "password");
  if (passwordField && typeof input.password === "string" && input.password.length > 0) {
    setNativeInputValue(passwordField, input.password);
    filledPassword = true;
  }

  const totpField = resolveFieldTarget(input.form, input.focusedInput, "totp");
  if (totpField && typeof input.totp === "string" && input.totp.length > 0) {
    setNativeInputValue(totpField, input.totp);
    filledTotp = true;
  }

  return { filledUsername, filledPassword, filledTotp };
}

export async function copyTotpAndToast(
  deps: { sendRuntimeMessage: RuntimeSender; toast: ShadowToast },
  totpCode: string,
): Promise<boolean> {
  if (!totpCode) {
    return false;
  }
  const copyRes = await deps.sendRuntimeMessage({
    type: "clipboard:copy",
    text: totpCode,
    isSensitive: true,
  });
  if (copyRes.ok && copyRes.result.copied) {
    deps.toast.show("Copied TOTP code");
    return true;
  }
  return false;
}

export async function fillVaultItem(
  deps: { sendRuntimeMessage: RuntimeSender; toast: ShadowToast },
  form: DetectedForm | null,
  item: VaultItem,
  options: {
    focusedInput?: HTMLInputElement | null;
    autoCopyTotp?: boolean;
    providedTotp?: string | null;
  } = {},
): Promise<FillVaultItemResult> {
  let totpCode = options.providedTotp ?? item.totpCode?.code ?? null;
  const hasTotp = Boolean(totpCode || item.login?.totp);
  const shouldResolveTotp =
    hasTotp && (options.autoCopyTotp !== false || Boolean(form?.totpField));

  if (!totpCode && shouldResolveTotp && item.login?.totp) {
    const totpRes = await deps.sendRuntimeMessage({
      type: "vault:generateTotp",
      itemId: item.id,
    });
    if (totpRes.ok) {
      totpCode = totpRes.result.code;
    }
  }

  const filled = fillCredentials({
    form,
    focusedInput: options.focusedInput,
    username: item.login?.username ?? null,
    password: item.login?.password ?? null,
    totp: totpCode,
  });

  let copiedTotp = false;
  if (totpCode && options.autoCopyTotp !== false) {
    copiedTotp = await copyTotpAndToast(deps, totpCode);
  }

  return {
    ...filled,
    copiedTotp,
  };
}

export async function fillTotpField(
  deps: { sendRuntimeMessage: RuntimeSender },
  field: HTMLInputElement,
  itemId: string,
): Promise<boolean> {
  const totpRes = await deps.sendRuntimeMessage({ type: "vault:generateTotp", itemId });
  if (!totpRes.ok || !totpRes.result.code) {
    return false;
  }
  setNativeInputValue(field, totpRes.result.code);
  return true;
}
