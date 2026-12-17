import { isRepromptSummary, type VaultItem } from "../shared/types.ts";
import { detectForms, findFormForInput, type DetectedForm } from "./formDetector.ts";
import type { RuntimeSender } from "./filler.ts";
import {
  REAL_COFFEE_HOST_ATTR,
  ShadowToast,
  attachIsolatedShadow,
  isOwnUiElement,
} from "./shadowUi.ts";

export interface CapturedCredentials {
  origin: string;
  title: string;
  username: string;
  password: string;
}

export type CaptureDecision =
  | { action: "none" }
  | { action: "save"; captured: CapturedCredentials }
  | { action: "update"; captured: CapturedCredentials; existingItem: VaultItem };

function normalizeUsername(value: string | null | undefined): string {
  return (value ?? "").trim().toLowerCase();
}

function capturedPasswordField(form: DetectedForm): HTMLInputElement | null {
  if (form.newPasswordField?.value) {
    return form.newPasswordField;
  }
  return form.passwordField;
}

function capturedPassword(form: DetectedForm): string {
  return capturedPasswordField(form)?.value ?? "";
}

function originHostName(origin: string, fallbackTitle: string): string {
  try {
    const parsed = new URL(origin);
    if (parsed.hostname) {
      return parsed.hostname;
    }
  } catch {
  }
  return fallbackTitle.trim() || "Login";
}

export async function evaluateCaptureDecision(
  sendRuntimeMessage: RuntimeSender,
  captured: CapturedCredentials,
): Promise<CaptureDecision> {
  if (!captured.password) {
    return { action: "none" };
  }

  const listRes = await sendRuntimeMessage({
    type: "vault:listItemsForUri",
    uri: captured.origin,
  });
  if (!listRes.ok) {
    return { action: "none" };
  }

  const loginItems = listRes.result.items.filter((item) => item.cipherType === "login");
  const normalizedTarget = normalizeUsername(captured.username);
  if (!normalizedTarget && loginItems.length !== 1) {
    return { action: "none" };
  }
  const matchingSummary = normalizedTarget
    ? loginItems.find((item) => normalizeUsername(item.username) === normalizedTarget)
    : loginItems[0];

  if (!matchingSummary) {
    return { action: "save", captured };
  }

  const itemRes = await sendRuntimeMessage({
    type: "vault:getItem",
    id: matchingSummary.id,
    recordUsage: false,
  });
  if (!itemRes.ok || isRepromptSummary(itemRes.result.item)) {
    return { action: "none" };
  }

  const existingItem = itemRes.result.item;
  if (existingItem.login?.password === captured.password) {
    return { action: "none" };
  }

  return { action: "update", captured, existingItem };
}

export interface SaveCaptureControllerOptions {
  sendRuntimeMessage: RuntimeSender;
  toast?: ShadowToast;
  isEnabled?: () => boolean;
}

export class SaveCaptureController {
  private readonly doc: Document;
  private readonly sendRuntimeMessage: RuntimeSender;
  private readonly toast: ShadowToast | undefined;
  private readonly isEnabled: () => boolean;
  private host: HTMLElement | null = null;
  private shadow: ShadowRoot | null = null;
  private activeDecision: Exclude<CaptureDecision, { action: "none" }> | null = null;
  private pendingUsername = "";
  private lastTracked: {
    form: DetectedForm;
    username: string;
    password: string;
  } | null = null;
  private lastEvaluatedKey = "";
  private inFlightKey = "";
  private captureSeq = 0;
  private observer: MutationObserver | null = null;
  private attached = false;

  private readonly onInputBound: (event: Event) => void;
  private readonly onSubmitBound: (event: Event) => void;
  private readonly onKeyDownBound: (event: Event) => void;
  private readonly onClickBound: (event: Event) => void;

  constructor(doc: Document, options: SaveCaptureControllerOptions) {
    this.doc = doc;
    this.sendRuntimeMessage = options.sendRuntimeMessage;
    this.toast = options.toast;
    this.isEnabled = options.isEnabled ?? (() => true);

    this.onInputBound = (event: Event) => {
      const target = event.target;
      if (!target || isOwnUiElement(target as Node)) {
        return;
      }
      if (target instanceof HTMLInputElement) {
        this.recordInputChange(target);
      }
    };

    this.onSubmitBound = (event: Event) => {
      const target = event.target;
      if (!target || isOwnUiElement(target as Node)) {
        return;
      }
      const forms = detectForms(this.doc);
      const matched =
        forms.find((f) => f.form === target) ??
        forms.find((f) => Boolean(capturedPassword(f)));
      if (matched) {
        void this.captureFromForm(matched);
      }
    };

    this.onKeyDownBound = (event: Event) => {
      const kb = event as KeyboardEvent;
      if (kb.key !== "Enter") {
        return;
      }
      const target = event.target;
      if (!target || isOwnUiElement(target as Node) || !(target instanceof HTMLInputElement)) {
        return;
      }
      this.recordInputChange(target);
      const forms = detectForms(this.doc);
      const matched = findFormForInput(target, forms);
      if (matched && (capturedPassword(matched) || matched.usernameField?.value)) {
        void this.captureFromForm(matched);
      }
    };

    this.onClickBound = (event: Event) => {
      const target = event.target;
      if (!target || isOwnUiElement(target as Node) || !(target instanceof Element)) {
        return;
      }
      const button = target.closest?.('button, input[type="submit"], [role="button"]');
      if (!button) {
        return;
      }
      const forms = detectForms(this.doc);
      const ownerForm = (button as HTMLButtonElement).form ?? button.closest?.("form") ?? null;
      const matched =
        (ownerForm ? forms.find((f) => f.form === ownerForm) : null) ??
        forms.find(
          (f) =>
            Boolean(capturedPassword(f)) &&
            (f.form === null || button.closest?.("form") === f.form),
        );
      if (matched && capturedPassword(matched)) {
        void this.captureFromForm(matched);
      }
    };
  }

  attach(): void {
    if (this.attached) {
      return;
    }
    this.attached = true;
    this.doc.addEventListener("input", this.onInputBound, true);
    this.doc.addEventListener("change", this.onInputBound, true);
    this.doc.addEventListener("submit", this.onSubmitBound, true);
    this.doc.addEventListener("keydown", this.onKeyDownBound, true);
    this.doc.addEventListener("click", this.onClickBound, true);

    if (typeof MutationObserver === "function") {
      const root = this.doc.body ?? this.doc.documentElement;
      if (root) {
        this.observer = new MutationObserver(() => {
          this.checkTrackedFormRemoved();
        });
        this.observer.observe(root, { childList: true, subtree: true });
      }
    }
  }

  destroy(): void {
    if (this.attached) {
      this.doc.removeEventListener("input", this.onInputBound, true);
      this.doc.removeEventListener("change", this.onInputBound, true);
      this.doc.removeEventListener("submit", this.onSubmitBound, true);
      this.doc.removeEventListener("keydown", this.onKeyDownBound, true);
      this.doc.removeEventListener("click", this.onClickBound, true);
      this.attached = false;
    }
    this.observer?.disconnect();
    this.observer = null;
    this.closeBanner();
  }

  isBannerOpen(): boolean {
    return this.activeDecision !== null && this.host !== null;
  }

  getBannerHost(): HTMLElement | null {
    return this.host;
  }

  getBannerShadowRoot(): ShadowRoot | null {
    return this.shadow;
  }

  closeBanner(): void {
    this.activeDecision = null;
    if (this.host) {
      this.host.remove();
      this.host = null;
      this.shadow = null;
    }
  }

  private currentOrigin(): string {
    const loc = this.doc.location;
    if (loc?.origin && loc.origin !== "null") {
      return loc.origin;
    }
    return loc?.href ?? "";
  }

  private captureDisabled(): boolean {
    if (this.isEnabled()) {
      return false;
    }
    this.lastTracked = null;
    this.pendingUsername = "";
    return true;
  }

  private recordInputChange(input: HTMLInputElement): void {
    if (this.captureDisabled()) {
      return;
    }
    const forms = detectForms(this.doc);
    const matched = findFormForInput(input, forms);
    if (!matched) {
      return;
    }
    const username = matched.usernameField?.value?.trim() ?? this.pendingUsername;
    if (matched.usernameField?.value?.trim()) {
      this.pendingUsername = matched.usernameField.value.trim();
    }
    const password = capturedPassword(matched);
    if (password) {
      this.lastTracked = {
        form: matched,
        username,
        password,
      };
    }
  }

  private checkTrackedFormRemoved(): void {
    if (!this.lastTracked || this.captureDisabled()) {
      return;
    }
    const passField = capturedPasswordField(this.lastTracked.form);
    if (passField && !passField.isConnected && this.lastTracked.password) {
      const captured: CapturedCredentials = {
        origin: this.currentOrigin(),
        title: this.doc.title ?? "",
        username: this.lastTracked.username,
        password: this.lastTracked.password,
      };
      this.lastTracked = null;
      void this.processCaptured(captured);
    }
  }

  private async captureFromForm(form: DetectedForm): Promise<void> {
    if (this.captureDisabled()) {
      return;
    }
    const usernameFromField = form.usernameField?.value?.trim() ?? "";
    if (usernameFromField) {
      this.pendingUsername = usernameFromField;
    }
    const username = usernameFromField || this.pendingUsername;
    const password = capturedPassword(form);
    if (!password) {
      return;
    }
    this.lastTracked = null;
    await this.processCaptured({
      origin: this.currentOrigin(),
      title: this.doc.title ?? "",
      username,
      password,
    });
  }

  async resumePendingCapture(): Promise<void> {
    if (!this.isEnabled()) {
      return;
    }
    let res;
    try {
      res = await this.sendRuntimeMessage({ type: "vault:takeCapture" });
    } catch {
      return;
    }
    if (!res.ok || !res.result.capture) {
      return;
    }
    const pending = res.result.capture;
    if (pending.origin !== this.currentOrigin()) {
      return;
    }
    await this.processCaptured({
      origin: pending.origin,
      title: pending.title,
      username: pending.username,
      password: pending.password,
    });
  }

  private async processCaptured(captured: CapturedCredentials): Promise<void> {
    if (!this.isEnabled()) {
      return;
    }
    const dedupKey = JSON.stringify([captured.origin, captured.username, captured.password]);
    if (dedupKey === this.inFlightKey) {
      return;
    }
    if (dedupKey === this.lastEvaluatedKey && this.isBannerOpen()) {
      return;
    }
    this.inFlightKey = dedupKey;
    this.lastEvaluatedKey = dedupKey;
    this.captureSeq += 1;
    const seq = this.captureSeq;

    try {
      const stashed = await this.sendRuntimeMessage({
        type: "vault:stashCapture",
        capture: {
          title: captured.title,
          username: captured.username,
          password: captured.password,
        },
      });
      if (!stashed.ok) {
        return;
      }
      const decision = await evaluateCaptureDecision(this.sendRuntimeMessage, captured);
      if (seq !== this.captureSeq) {
        return;
      }
      if (decision.action === "none") {
        await this.discardPending();
        return;
      }
      this.showBanner(decision);
    } catch {
    } finally {
      if (this.inFlightKey === dedupKey) {
        this.inFlightKey = "";
      }
    }
  }

  private showBanner(decision: Exclude<CaptureDecision, { action: "none" }>): void {
    this.activeDecision = decision;
    this.ensureMounted();
    if (!this.shadow) {
      return;
    }

    const style = this.doc.createElement("style");
    style.textContent = [
      ":host { all: initial; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; }",
      ".rc-banner { width: 320px; background: #ffffff; color: #1c1917; border: 1px solid #d6d3d1; border-radius: 12px; box-shadow: 0 14px 36px rgba(0, 0, 0, 0.22); padding: 14px; display: flex; flex-direction: column; gap: 10px; box-sizing: border-box; }",
      ".rc-heading { font-size: 14px; font-weight: 700; color: #1c1917; }",
      ".rc-sub { font-size: 12px; color: #57534e; word-break: break-word; }",
      ".rc-actions { display: flex; justify-content: flex-end; gap: 8px; }",
      ".rc-btn { border-radius: 8px; padding: 7px 12px; font-size: 12px; font-weight: 600; cursor: pointer; border: 1px solid transparent; }",
      ".rc-btn-secondary { background: #f5f5f4; color: #44403c; border-color: #d6d3d1; }",
      ".rc-btn-primary { background: #1c1917; color: #fef3c7; }",
    ].join(" ");

    const card = this.doc.createElement("div");
    card.className = "rc-banner";
    card.setAttribute("role", "dialog");

    const heading = this.doc.createElement("div");
    heading.className = "rc-heading";
    if (decision.action === "save") {
      heading.textContent = "Save login to Real Coffee?";
    } else {
      heading.textContent = decision.captured.username
        ? `Update password for ${decision.captured.username}?`
        : "Update password in Real Coffee?";
    }

    const sub = this.doc.createElement("div");
    sub.className = "rc-sub";
    sub.textContent =
      decision.action === "save"
        ? decision.captured.username || originHostName(decision.captured.origin, decision.captured.title)
        : decision.existingItem.name ||
          originHostName(decision.captured.origin, decision.captured.title);

    const actions = this.doc.createElement("div");
    actions.className = "rc-actions";

    const dismissBtn = this.doc.createElement("button");
    dismissBtn.setAttribute("type", "button");
    dismissBtn.setAttribute("data-action", "dismiss");
    dismissBtn.className = "rc-btn rc-btn-secondary";
    dismissBtn.textContent = "Not now";
    dismissBtn.addEventListener("click", () => {
      this.closeBanner();
      void this.discardPending();
    });

    const confirmBtn = this.doc.createElement("button");
    confirmBtn.setAttribute("type", "button");
    confirmBtn.setAttribute("data-action", "confirm");
    confirmBtn.className = "rc-btn rc-btn-primary";
    confirmBtn.textContent = decision.action === "save" ? "Save" : "Update";
    confirmBtn.addEventListener("click", () => {
      void this.persistActiveDecision();
    });

    actions.appendChild(dismissBtn);
    actions.appendChild(confirmBtn);
    card.appendChild(heading);
    card.appendChild(sub);
    card.appendChild(actions);
    this.shadow.replaceChildren(style, card);
  }

  private async persistActiveDecision(): Promise<void> {
    const decision = this.activeDecision;
    if (!decision) {
      return;
    }
    this.closeBanner();
    void this.discardPending();

    if (decision.action === "save") {
      const res = await this.sendRuntimeMessage({
        type: "vault:createItem",
        item: {
          cipherType: "login",
          name: originHostName(decision.captured.origin, decision.captured.title),
          login: {
            username: decision.captured.username || null,
            password: decision.captured.password,
            uris: [{ uri: decision.captured.origin, matchType: null }],
          },
        },
      });
      if (res.ok) {
        this.toast?.show("Login saved");
      }
      return;
    }

    const res = await this.sendRuntimeMessage({
      type: "vault:updateItem",
      item: {
        id: decision.existingItem.id,
        login: {
          username:
            decision.existingItem.login?.username ??
            (decision.captured.username || null),
          password: decision.captured.password,
        },
      },
    });
    if (res.ok) {
      this.toast?.show("Password updated");
    }
  }

  private async discardPending(): Promise<void> {
    try {
      await this.sendRuntimeMessage({ type: "vault:discardCapture" });
    } catch {
    }
  }

  private ensureMounted(): void {
    if (this.host && this.host.isConnected) {
      return;
    }
    const mountTarget = this.doc.body ?? this.doc.documentElement;
    if (!mountTarget) {
      return;
    }
    const host = this.doc.createElement("div");
    host.setAttribute(REAL_COFFEE_HOST_ATTR, "save-banner");
    host.style.position = "fixed";
    host.style.top = "16px";
    host.style.right = "16px";
    host.style.zIndex = "2147483647";
    const shadow = attachIsolatedShadow(host);
    mountTarget.appendChild(host);
    this.host = host;
    this.shadow = shadow;
  }
}
