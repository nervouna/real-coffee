import type { PasskeySummary, VaultItemSummary } from "../shared/types.ts";
import { REAL_COFFEE_HOST_ATTR, applyHostShield, attachIsolatedShadow } from "./shadowUi.ts";

export const PASSKEY_PROMPT_INTERACTION_DELAY_MS = 500;

export interface PasskeyPromptOptions {
  now?: () => number;
  interactionDelayMs?: number;
}

export type PasskeyBiometricsDecision = "unlock" | "fallback";
export type PasskeyWasmLockDecision = "retry" | "fallback";

export type PasskeyGetDecision =
  | { action: "assert"; passkey: PasskeySummary }
  | { action: "fallback" };

export type PasskeyCreateDecision =
  | { action: "create"; targetItemId: string | null; itemName: string | null }
  | { action: "fallback" };

export interface PasskeyLockedPromptParams {
  mode: "create" | "get";
  rpId: string;
  message?: string | null;
}

export interface PasskeyGetChooserParams {
  rpId: string;
  passkeys: PasskeySummary[];
}

export interface PasskeyCreateConfirmationParams {
  rpId: string;
  rpName: string | null;
  userName: string;
  userDisplayName: string | null;
  existingLogins: VaultItemSummary[];
  message?: string | null;
}

function buildStyles(): string {
  return [
    ":host { all: initial; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; color: #1c1917; }",
    ".rc-backdrop { position: fixed; inset: 0; background: rgba(12, 10, 9, 0.45); display: flex; align-items: center; justify-content: center; padding: 16px; z-index: 2147483647; }",
    ".rc-dialog { width: min(390px, 100%); background: #fafaf9; color: #1c1917; border: 1px solid #d6d3d1; border-radius: 14px; box-shadow: 0 20px 44px rgba(0, 0, 0, 0.28); padding: 18px; display: flex; flex-direction: column; gap: 12px; box-sizing: border-box; }",
    ".rc-header { display: flex; align-items: center; justify-content: space-between; gap: 8px; }",
    ".rc-brand { font-size: 11px; font-weight: 700; letter-spacing: 0.04em; text-transform: uppercase; color: #92400e; }",
    ".rc-rp { font-size: 12px; color: #57534e; max-width: 220px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }",
    ".rc-title { margin: 0; font-size: 16px; font-weight: 700; color: #1c1917; }",
    ".rc-subtitle { margin: 0; font-size: 13px; line-height: 1.4; color: #44403c; }",
    ".rc-error { background: #fef2f2; color: #991b1b; border: 1px solid #fecaca; border-radius: 8px; padding: 8px 10px; font-size: 12px; line-height: 1.35; }",
    ".rc-list { display: flex; flex-direction: column; gap: 6px; max-height: 220px; overflow-y: auto; }",
    ".rc-option { display: flex; flex-direction: column; align-items: flex-start; gap: 2px; width: 100%; padding: 9px 11px; border-radius: 9px; border: 1px solid #d6d3d1; background: #ffffff; color: #1c1917; text-align: left; cursor: pointer; font: inherit; box-sizing: border-box; }",
    ".rc-option:hover { border-color: #a8a29e; background: #f5f5f4; }",
    ".rc-option.rc-selected, .rc-option[aria-checked='true'] { border-color: #b45309; background: #fef3c7; }",
    ".rc-opt-title { font-size: 13px; font-weight: 600; color: #1c1917; }",
    ".rc-opt-sub { font-size: 12px; color: #57534e; }",
    ".rc-field { display: flex; flex-direction: column; gap: 4px; }",
    ".rc-field-label { font-size: 12px; font-weight: 600; color: #44403c; }",
    ".rc-input { width: 100%; box-sizing: border-box; border: 1px solid #d6d3d1; border-radius: 8px; padding: 7px 10px; font: inherit; font-size: 13px; background: #ffffff; color: #1c1917; }",
    ".rc-actions { display: flex; justify-content: flex-end; gap: 8px; margin-top: 2px; flex-wrap: wrap; }",
    ".rc-btn { border-radius: 8px; padding: 8px 12px; font: inherit; font-size: 13px; font-weight: 600; cursor: pointer; border: 1px solid transparent; }",
    ".rc-btn-primary { background: #b45309; color: #ffffff; }",
    ".rc-btn-primary:hover { background: #92400e; }",
    ".rc-btn-secondary { background: #ffffff; color: #44403c; border-color: #d6d3d1; }",
    ".rc-btn-secondary:hover { background: #f5f5f4; }",
  ].join(" ");
}

export class PasskeyPrompt {
  private readonly doc: Document;
  private host: HTMLElement | null = null;
  private shadow: ShadowRoot | null = null;
  private activeCancel: (() => void) | null = null;
  private onKeyDownHandler: ((event: Event) => void) | null = null;
  private readonly now: () => number;
  private readonly interactionDelayMs: number;
  private shownAt = 0;

  constructor(doc: Document, options: PasskeyPromptOptions = {}) {
    this.doc = doc;
    this.now = options.now ?? (() => Date.now());
    this.interactionDelayMs = options.interactionDelayMs ?? PASSKEY_PROMPT_INTERACTION_DELAY_MS;
  }

  private acceptsApproval(event: Event | null | undefined): boolean {
    if (!event || event.isTrusted !== true) {
      return false;
    }
    return this.now() - this.shownAt >= this.interactionDelayMs;
  }

  private onApproval(handler: () => void): (event: Event) => void {
    return (event: Event) => {
      if (this.acceptsApproval(event)) {
        handler();
      }
    };
  }

  private onTrusted(handler: () => void): (event: Event) => void {
    return (event: Event) => {
      if (event.isTrusted === true) {
        handler();
      }
    };
  }

  getHostElement(): HTMLElement | null {
    return this.host;
  }

  getShadowRoot(): ShadowRoot | null {
    return this.shadow;
  }

  isOpen(): boolean {
    return this.activeCancel !== null;
  }

  cancel(): void {
    this.activeCancel?.();
  }

  destroy(): void {
    this.cancel();
    this.unmount();
  }

  openLockedBiometrics(params: PasskeyLockedPromptParams): Promise<PasskeyBiometricsDecision> {
    return this.openSession<"unlock" | "fallback">("fallback", ({ dialog, finish }) => {
      this.appendHeader(dialog, params.rpId);

      const title = this.doc.createElement("h2");
      title.className = "rc-title";
      title.textContent = "Unlock with Touch ID";
      dialog.appendChild(title);

      const subtitle = this.doc.createElement("p");
      subtitle.className = "rc-subtitle";
      subtitle.textContent =
        params.mode === "create"
          ? `Unlock Real Coffee to save a passkey for ${params.rpId}.`
          : `Unlock Real Coffee to sign in to ${params.rpId} with a saved passkey.`;
      dialog.appendChild(subtitle);

      this.appendErrorBanner(dialog, params.message);

      const actions = this.doc.createElement("div");
      actions.className = "rc-actions";

      const fallbackBtn = this.makeButton("Use device passkey", "rc-btn rc-btn-secondary", "fallback");
      fallbackBtn.addEventListener("click", this.onTrusted(() => finish("fallback")));

      const unlockBtn = this.makeButton(
        "Unlock with Touch ID",
        "rc-btn rc-btn-primary",
        "unlock-biometrics",
      );
      unlockBtn.addEventListener("click", this.onApproval(() => finish("unlock")));

      actions.appendChild(fallbackBtn);
      actions.appendChild(unlockBtn);
      dialog.appendChild(actions);

      return {
        onEnter: () => finish("unlock"),
      };
    });
  }

  openLockedWasm(params: PasskeyLockedPromptParams): Promise<PasskeyWasmLockDecision> {
    return this.openSession<"retry" | "fallback">("fallback", ({ dialog, finish }) => {
      this.appendHeader(dialog, params.rpId);

      const title = this.doc.createElement("h2");
      title.className = "rc-title";
      title.textContent = "Real Coffee Vault is Locked";
      dialog.appendChild(title);

      const subtitle = this.doc.createElement("p");
      subtitle.className = "rc-subtitle";
      subtitle.textContent =
        params.mode === "create"
          ? `Unlock Real Coffee from the browser toolbar popup to save a passkey for ${params.rpId}, then click Retry.`
          : `Unlock Real Coffee from the browser toolbar popup to access passkeys for ${params.rpId}, then click Retry.`;
      dialog.appendChild(subtitle);

      this.appendErrorBanner(dialog, params.message);

      const actions = this.doc.createElement("div");
      actions.className = "rc-actions";

      const fallbackBtn = this.makeButton("Use device passkey", "rc-btn rc-btn-secondary", "fallback");
      fallbackBtn.addEventListener("click", this.onTrusted(() => finish("fallback")));

      const retryBtn = this.makeButton("Retry", "rc-btn rc-btn-primary", "retry");
      retryBtn.addEventListener("click", this.onApproval(() => finish("retry")));

      actions.appendChild(fallbackBtn);
      actions.appendChild(retryBtn);
      dialog.appendChild(actions);

      return {
        onEnter: () => finish("retry"),
      };
    });
  }

  openGetChooser(params: PasskeyGetChooserParams): Promise<PasskeyGetDecision> {
    return this.openSession<PasskeyGetDecision>(
      { action: "fallback" },
      ({ dialog, finish }) => {
        this.appendHeader(dialog, params.rpId);

        const title = this.doc.createElement("h2");
        title.className = "rc-title";
        title.textContent = "Choose a passkey";
        dialog.appendChild(title);

        const subtitle = this.doc.createElement("p");
        subtitle.className = "rc-subtitle";
        subtitle.textContent = `Sign in to ${params.rpId} with Real Coffee.`;
        dialog.appendChild(subtitle);

        let selectedIndex = 0;
        const list = this.doc.createElement("div");
        list.className = "rc-list";
        list.setAttribute("role", "listbox");

        const rowElements: HTMLElement[] = [];
        const updateSelection = (nextIndex: number): void => {
          if (params.passkeys.length === 0) {
            return;
          }
          selectedIndex = ((nextIndex % params.passkeys.length) + params.passkeys.length) % params.passkeys.length;
          for (let i = 0; i < rowElements.length; i += 1) {
            const row = rowElements[i]!;
            const isSelected = i === selectedIndex;
            row.classList.toggle("rc-selected", isSelected);
            row.setAttribute("aria-selected", isSelected ? "true" : "false");
          }
        };

        params.passkeys.forEach((pk, index) => {
          const btn = this.doc.createElement("button");
          btn.setAttribute("type", "button");
          btn.setAttribute("role", "option");
          btn.setAttribute("data-passkey-index", String(index));
          btn.className = index === 0 ? "rc-option rc-selected" : "rc-option";
          btn.setAttribute("aria-selected", index === 0 ? "true" : "false");

          const titleEl = this.doc.createElement("span");
          titleEl.className = "rc-opt-title";
          titleEl.textContent = pk.itemName || pk.rpName || params.rpId;

          const subText = pk.userName ?? pk.username ?? pk.userDisplayName ?? pk.rpId ?? params.rpId;
          const subEl = this.doc.createElement("span");
          subEl.className = "rc-opt-sub";
          subEl.textContent = subText;

          btn.appendChild(titleEl);
          btn.appendChild(subEl);
          btn.addEventListener("click", this.onApproval(() => updateSelection(index)));

          list.appendChild(btn);
          rowElements.push(btn);
        });

        dialog.appendChild(list);

        const actions = this.doc.createElement("div");
        actions.className = "rc-actions";

        const fallbackBtn = this.makeButton(
          "Use device passkey",
          "rc-btn rc-btn-secondary",
          "fallback",
        );
        fallbackBtn.addEventListener("click", this.onTrusted(() => finish({ action: "fallback" })));

        const confirmBtn = this.makeButton("Use passkey", "rc-btn rc-btn-primary", "confirm");
        confirmBtn.addEventListener(
          "click",
          this.onApproval(() => {
            const chosen = params.passkeys[selectedIndex];
            if (!chosen) {
              finish({ action: "fallback" });
              return;
            }
            finish({ action: "assert", passkey: chosen });
          }),
        );

        actions.appendChild(fallbackBtn);
        actions.appendChild(confirmBtn);
        dialog.appendChild(actions);

        return {
          onArrowDown: () => updateSelection(selectedIndex + 1),
          onArrowUp: () => updateSelection(selectedIndex - 1),
          onEnter: () => {
            const chosen = params.passkeys[selectedIndex];
            if (chosen) {
              finish({ action: "assert", passkey: chosen });
            }
          },
        };
      },
    );
  }

  openCreateConfirmation(
    params: PasskeyCreateConfirmationParams,
  ): Promise<PasskeyCreateDecision> {
    return this.openSession<PasskeyCreateDecision>(
      { action: "fallback" },
      ({ dialog, finish }) => {
        this.appendHeader(dialog, params.rpId);

        const title = this.doc.createElement("h2");
        title.className = "rc-title";
        title.textContent = "Save passkey to Real Coffee?";
        dialog.appendChild(title);

        const subtitle = this.doc.createElement("p");
        subtitle.className = "rc-subtitle";
        const accountLabel = params.userDisplayName
          ? `${params.userDisplayName} (${params.userName})`
          : params.userName;
        subtitle.textContent = `Account: ${accountLabel} on ${params.rpName || params.rpId}`;
        dialog.appendChild(subtitle);

        this.appendErrorBanner(dialog, params.message);

        const normalizedUser = params.userName.trim().toLowerCase();
        const defaultMatch = normalizedUser
          ? params.existingLogins.find(
              (login) => (login.username ?? "").trim().toLowerCase() === normalizedUser,
            )
          : undefined;
        let selectedTargetId = defaultMatch ? defaultMatch.id : "__new__";

        const list = this.doc.createElement("div");
        list.className = "rc-list";
        list.setAttribute("role", "radiogroup");

        const radioButtons: Array<{ id: string; el: HTMLElement }> = [];
        const nameFieldWrap = this.doc.createElement("div");
        nameFieldWrap.className = "rc-field";

        const nameLabel = this.doc.createElement("label");
        nameLabel.className = "rc-field-label";
        nameLabel.textContent = "New login item name";

        const nameInput = this.doc.createElement("input") as HTMLInputElement;
        nameInput.setAttribute("type", "text");
        nameInput.className = "rc-input";
        nameInput.value = params.rpName?.trim() || params.rpId;
        nameFieldWrap.appendChild(nameLabel);
        nameFieldWrap.appendChild(nameInput);

        const syncRadioState = (): void => {
          for (const entry of radioButtons) {
            const isSelected = entry.id === selectedTargetId;
            entry.el.setAttribute("aria-checked", isSelected ? "true" : "false");
            entry.el.classList.toggle("rc-selected", isSelected);
          }
          const isNew = selectedTargetId === "__new__";
          nameInput.disabled = !isNew;
          nameFieldWrap.hidden = !isNew;
          nameFieldWrap.style.display = isNew ? "flex" : "none";
        };

        for (const login of params.existingLogins) {
          const btn = this.doc.createElement("button");
          btn.setAttribute("type", "button");
          btn.setAttribute("role", "radio");
          btn.setAttribute("data-target-id", login.id);
          btn.className = "rc-option";

          const itemTitle = this.doc.createElement("span");
          itemTitle.className = "rc-opt-title";
          itemTitle.textContent = login.name;

          const itemSub = this.doc.createElement("span");
          itemSub.className = "rc-opt-sub";
          itemSub.textContent = login.username
            ? `Attach to existing login (${login.username})`
            : "Attach to existing login";

          btn.appendChild(itemTitle);
          btn.appendChild(itemSub);
          btn.addEventListener(
            "click",
            this.onApproval(() => {
              selectedTargetId = login.id;
              syncRadioState();
            }),
          );

          list.appendChild(btn);
          radioButtons.push({ id: login.id, el: btn });
        }

        const newBtn = this.doc.createElement("button");
        newBtn.setAttribute("type", "button");
        newBtn.setAttribute("role", "radio");
        newBtn.setAttribute("data-target-id", "__new__");
        newBtn.className = "rc-option";

        const newTitle = this.doc.createElement("span");
        newTitle.className = "rc-opt-title";
        newTitle.textContent = "Create new login item";

        const newSub = this.doc.createElement("span");
        newSub.className = "rc-opt-sub";
        newSub.textContent = params.userName || params.rpId;

        newBtn.appendChild(newTitle);
        newBtn.appendChild(newSub);
        newBtn.addEventListener(
          "click",
          this.onApproval(() => {
            selectedTargetId = "__new__";
            syncRadioState();
          }),
        );
        list.appendChild(newBtn);
        radioButtons.push({ id: "__new__", el: newBtn });

        syncRadioState();
        dialog.appendChild(list);
        dialog.appendChild(nameFieldWrap);

        const actions = this.doc.createElement("div");
        actions.className = "rc-actions";

        const fallbackBtn = this.makeButton(
          "Use device passkey",
          "rc-btn rc-btn-secondary",
          "fallback",
        );
        fallbackBtn.addEventListener("click", this.onTrusted(() => finish({ action: "fallback" })));

        const confirmBtn = this.makeButton("Save passkey", "rc-btn rc-btn-primary", "confirm");
        const submitConfirm = (): void => {
          if (selectedTargetId === "__new__") {
            const chosenName = nameInput.value.trim() || params.rpName?.trim() || params.rpId;
            finish({ action: "create", targetItemId: null, itemName: chosenName });
            return;
          }
          finish({ action: "create", targetItemId: selectedTargetId, itemName: null });
        };
        confirmBtn.addEventListener("click", this.onApproval(submitConfirm));

        actions.appendChild(fallbackBtn);
        actions.appendChild(confirmBtn);
        dialog.appendChild(actions);

        return {
          onEnter: submitConfirm,
        };
      },
    );
  }

  private openSession<T>(
    fallbackValue: T,
    render: (ctx: { dialog: HTMLElement; finish: (value: T) => void }) => {
      onEnter?: () => void;
      onArrowDown?: () => void;
      onArrowUp?: () => void;
    },
  ): Promise<T> {
    this.cancel();
    this.ensureMounted();

    return new Promise<T>((resolve) => {
      if (!this.shadow) {
        resolve(fallbackValue);
        return;
      }

      let settled = false;
      const cleanup = (): void => {
        if (this.onKeyDownHandler) {
          this.doc.removeEventListener("keydown", this.onKeyDownHandler);
          this.onKeyDownHandler = null;
        }
        this.activeCancel = null;
        this.unmount();
      };

      const finish = (value: T): void => {
        if (settled) {
          return;
        }
        settled = true;
        cleanup();
        resolve(value);
      };

      this.activeCancel = () => finish(fallbackValue);

      const style = this.doc.createElement("style");
      style.textContent = buildStyles();

      const backdrop = this.doc.createElement("div");
      backdrop.className = "rc-backdrop";
      backdrop.addEventListener("click", (event: Event) => {
        if (event.isTrusted === true && event.target === backdrop) {
          finish(fallbackValue);
        }
      });

      const dialog = this.doc.createElement("div");
      dialog.className = "rc-dialog";
      dialog.setAttribute("role", "dialog");
      dialog.setAttribute("aria-modal", "true");

      const hooks = render({ dialog, finish });
      backdrop.appendChild(dialog);
      this.shadow.replaceChildren(style, backdrop);
      this.shownAt = this.now();

      this.onKeyDownHandler = (event: Event) => {
        const keyEvent = event as KeyboardEvent;
        if (keyEvent.isTrusted !== true) {
          return;
        }
        if (keyEvent.key === "Escape") {
          keyEvent.preventDefault?.();
          keyEvent.stopPropagation?.();
          finish(fallbackValue);
          return;
        }
        if (!this.acceptsApproval(keyEvent)) {
          return;
        }
        if (keyEvent.key === "ArrowDown" && hooks.onArrowDown) {
          keyEvent.preventDefault?.();
          hooks.onArrowDown();
          return;
        }
        if (keyEvent.key === "ArrowUp" && hooks.onArrowUp) {
          keyEvent.preventDefault?.();
          hooks.onArrowUp();
          return;
        }
        if (keyEvent.key === "Enter" && hooks.onEnter) {
          keyEvent.preventDefault?.();
          hooks.onEnter();
        }
      };
      this.doc.addEventListener("keydown", this.onKeyDownHandler);
    });
  }

  private appendHeader(dialog: HTMLElement, rpId: string): void {
    const header = this.doc.createElement("div");
    header.className = "rc-header";

    const brand = this.doc.createElement("span");
    brand.className = "rc-brand";
    brand.textContent = "Real Coffee Passkey";

    const rpLabel = this.doc.createElement("span");
    rpLabel.className = "rc-rp";
    rpLabel.textContent = rpId;

    header.appendChild(brand);
    header.appendChild(rpLabel);
    dialog.appendChild(header);
  }

  private appendErrorBanner(dialog: HTMLElement, message: string | null | undefined): void {
    const text = message?.trim();
    if (!text) {
      return;
    }
    const banner = this.doc.createElement("div");
    banner.className = "rc-error";
    banner.setAttribute("role", "alert");
    banner.textContent = text;
    dialog.appendChild(banner);
  }

  private makeButton(label: string, className: string, action: string): HTMLElement {
    const btn = this.doc.createElement("button");
    btn.setAttribute("type", "button");
    btn.setAttribute("data-action", action);
    btn.className = className;
    btn.textContent = label;
    return btn;
  }

  private ensureMounted(): void {
    if (this.host && this.host.isConnected && this.shadow) {
      return;
    }
    const mountTarget = this.doc.body ?? this.doc.documentElement;
    if (!mountTarget) {
      return;
    }
    const host = this.doc.createElement("div");
    host.setAttribute(REAL_COFFEE_HOST_ATTR, "passkey-modal");
    applyHostShield(host, { top: "0", left: "0" });
    const shadow = attachIsolatedShadow(host);
    mountTarget.appendChild(host);
    this.host = host;
    this.shadow = shadow;
  }

  private unmount(): void {
    if (this.host) {
      this.host.remove();
      this.host = null;
      this.shadow = null;
    }
  }
}
