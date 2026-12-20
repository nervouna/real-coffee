import type { CardSuggestion } from "../shared/card.ts";
import type { CardControl } from "./cardFields.ts";
import type { VaultItemSummary } from "../shared/types.ts";
import {
  REAL_COFFEE_HOST_ATTR,
  applyHostShield,
  attachIsolatedShadow,
  isHostVisible,
  isOwnUiElement,
} from "./shadowUi.ts";

export type LockedDropdownMode = "biometrics" | "wasm" | "signedOut";

export interface InlineDropdownCallbacks {
  onSelectItem: (item: VaultItemSummary) => void;
  onUnlockBiometrics: () => void;
  onLockedAction: (mode: Exclude<LockedDropdownMode, "biometrics">) => void;
}

type DropdownRow =
  | { kind: "card"; suggestion: CardSuggestion; select: () => void }
  | { kind: "item"; item: VaultItemSummary }
  | { kind: "locked"; mode: LockedDropdownMode; title: string; subtitle: string };

export class InlineDropdown {
  private readonly doc: Document;
  private readonly callbacks: InlineDropdownCallbacks;
  private host: HTMLElement | null = null;
  private shadow: ShadowRoot | null = null;
  private anchor: CardControl | null = null;
  private rows: DropdownRow[] = [];
  private activeIndex = 0;
  private open = false;
  private readonly onDocMouseDownBound: (event: Event) => void;

  constructor(doc: Document, callbacks: InlineDropdownCallbacks) {
    this.doc = doc;
    this.callbacks = callbacks;
    this.onDocMouseDownBound = (event: Event) => {
      const target = event.target as Node | null;
      if (!this.open) {
        return;
      }
      if (target && (target === this.anchor || isOwnUiElement(target))) {
        return;
      }
      this.close();
    };
    this.doc.addEventListener("mousedown", this.onDocMouseDownBound, true);
  }

  openForItems(anchor: HTMLInputElement, items: VaultItemSummary[]): void {
    if (items.length === 0) {
      this.close();
      return;
    }
    this.anchor = anchor;
    this.rows = items.map((item) => ({ kind: "item", item }));
    this.activeIndex = 0;
    this.open = true;
    this.render();
    this.reposition();
  }

  openForCards(anchor: CardControl, cards: CardSuggestion[], choose: (index: number) => void): void {
    if (!cards.length) {
      this.close();
      return;
    }
    this.anchor = anchor;
    this.rows = cards.map((suggestion, index) => ({ kind: "card", suggestion, select: () => choose(index) }));
    this.activeIndex = 0;
    this.open = true;
    this.render();
    this.reposition();
  }

  openLocked(
    anchor: CardControl,
    mode: LockedDropdownMode,
    subtitle?: string,
  ): void {
    this.anchor = anchor;
    const title = mode === "biometrics" ? "Unlock with Touch ID" : "Vault Locked";
    const fallbackSubtitle =
      mode === "biometrics"
        ? "Unlock Real Coffee to autofill"
        : mode === "signedOut"
          ? "Open Real Coffee extension to sign in"
          : "Open Real Coffee extension to unlock";
    this.rows = [
      {
        kind: "locked",
        mode,
        title,
        subtitle: subtitle ?? fallbackSubtitle,
      },
    ];
    this.activeIndex = 0;
    this.open = true;
    this.render();
    this.reposition();
  }

  close(): void {
    this.open = false;
    this.rows = [];
    this.activeIndex = 0;
    this.anchor = null;
    if (this.host) {
      this.host.remove();
      this.host = null;
      this.shadow = null;
    }
  }

  isOpen(): boolean {
    return this.open;
  }

  getAnchor(): HTMLInputElement | null {
    return this.anchor instanceof HTMLInputElement ? this.anchor : null;
  }

  getActiveIndex(): number {
    return this.activeIndex;
  }

  getHostElement(): HTMLElement | null {
    return this.host;
  }

  getShadowRoot(): ShadowRoot | null {
    return this.shadow;
  }

  handleKeyDown(event: KeyboardEvent): boolean {
    if (!this.open || this.rows.length === 0) {
      return false;
    }
    if (event.isTrusted !== true || !this.isActivatable() || event.target !== this.anchor) {
      return false;
    }
    if (this.rows[0]?.kind === "card" && event.key !== "Escape") {
      return false;
    }
    if (event.key === "ArrowDown") {
      event.preventDefault();
      this.activeIndex = (this.activeIndex + 1) % this.rows.length;
      this.syncActiveSelection();
      return true;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      this.activeIndex = (this.activeIndex - 1 + this.rows.length) % this.rows.length;
      this.syncActiveSelection();
      return true;
    }
    if (event.key === "Enter") {
      event.preventDefault();
      this.activateIndex(this.activeIndex);
      return true;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      this.close();
      return true;
    }
    return false;
  }

  reposition(): void {
    if (!this.open || !this.host || !this.anchor) {
      return;
    }
    if (typeof this.anchor.getBoundingClientRect !== "function") {
      return;
    }
    const rect = this.anchor.getBoundingClientRect();
    const width = Math.max(Math.round(rect.width), 260);
    applyHostShield(this.host, {
      top: `${Math.round(rect.bottom + 4)}px`,
      left: `${Math.round(Math.max(8, rect.left))}px`,
      "min-width": `${width}px`,
    });
  }

  destroy(): void {
    this.doc.removeEventListener("mousedown", this.onDocMouseDownBound, true);
    this.close();
  }

  private isActivatable(): boolean {
    return this.open && isHostVisible(this.host);
  }

  private activateIndex(index: number): void {
    const row = this.rows[index];
    if (!row) {
      return;
    }
    this.close();
    if (row.kind === "card") {
      row.select();
      return;
    }
    if (row.kind === "item") {
      this.callbacks.onSelectItem(row.item);
      return;
    }
    if (row.mode === "biometrics") {
      this.callbacks.onUnlockBiometrics();
      return;
    }
    this.callbacks.onLockedAction(row.mode);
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
    host.setAttribute(REAL_COFFEE_HOST_ATTR, "dropdown");
    applyHostShield(host);
    const shadow = attachIsolatedShadow(host);
    mountTarget.appendChild(host);
    this.host = host;
    this.shadow = shadow;
  }

  private render(): void {
    this.ensureMounted();
    if (!this.shadow) {
      return;
    }

    const style = this.doc.createElement("style");
    style.textContent = [
      ":host { all: initial; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; }",
      ".rc-dropdown { background: #ffffff; color: #1c1917; border: 1px solid #d6d3d1; border-radius: 10px; box-shadow: 0 12px 32px rgba(0, 0, 0, 0.18); overflow: hidden; max-height: 260px; overflow-y: auto; padding: 4px; box-sizing: border-box; }",
      ".rc-row { width: 100%; border: 0; background: transparent; text-align: left; padding: 8px 10px; border-radius: 6px; cursor: pointer; display: flex; align-items: center; justify-content: space-between; gap: 10px; color: inherit; font: inherit; }",
      ".rc-row.active, .rc-row:hover { background: #fef3c7; }",
      ".rc-main { display: flex; flex-direction: column; min-width: 0; }",
      ".rc-title { font-size: 13px; font-weight: 600; color: #1c1917; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }",
      ".rc-sub { font-size: 12px; color: #57534e; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }",
      ".rc-badge { font-size: 10px; font-weight: 700; letter-spacing: 0.04em; padding: 2px 6px; border-radius: 999px; background: #1c1917; color: #fef3c7; flex-shrink: 0; }",
      ".rc-lock-badge { font-size: 10px; font-weight: 600; padding: 2px 6px; border-radius: 999px; background: #e7e5e4; color: #44403c; flex-shrink: 0; }",
    ].join(" ");

    const list = this.doc.createElement("div");
    list.className = "rc-dropdown";
    list.setAttribute("role", "listbox");

    this.rows.forEach((row, index) => {
      const btn = this.doc.createElement("button");
      btn.setAttribute("type", "button");
      btn.setAttribute("role", "option");
      btn.setAttribute("data-index", String(index));
      const active = index === this.activeIndex;
      btn.setAttribute("aria-selected", active ? "true" : "false");
      btn.className = active ? "rc-row active" : "rc-row";

      const main = this.doc.createElement("span");
      main.className = "rc-main";
      const title = this.doc.createElement("span");
      title.className = "rc-title";
      const sub = this.doc.createElement("span");
      sub.className = "rc-sub";

      if (row.kind === "card") {
        title.textContent = row.suggestion.name;
        const lastFour = row.suggestion.lastFour;
        sub.textContent = lastFour && /^\d{4}$/.test(lastFour) ? "•••• " + lastFour : "Payment card";
        main.appendChild(title);
        main.appendChild(sub);
        btn.appendChild(main);
      } else if (row.kind === "item") {
        title.textContent = row.item.name;
        sub.textContent = row.item.username ?? "No username";
        main.appendChild(title);
        main.appendChild(sub);
        btn.appendChild(main);
        if (row.item.hasTotp) {
          const badge = this.doc.createElement("span");
          badge.className = "rc-badge";
          badge.textContent = "TOTP";
          btn.appendChild(badge);
        }
      } else {
        title.textContent = row.title;
        sub.textContent = row.subtitle;
        main.appendChild(title);
        main.appendChild(sub);
        btn.appendChild(main);
        const badge = this.doc.createElement("span");
        badge.className = "rc-lock-badge";
        badge.textContent = row.mode === "biometrics" ? "Touch ID" : "Locked";
        btn.appendChild(badge);
      }

      btn.addEventListener("mousedown", (event) => {
        event.preventDefault();
      });
      btn.addEventListener("click", (event: Event) => {
        if (event.isTrusted !== true || !this.isActivatable() || this.rows[index] !== row) {
          return;
        }
        this.activateIndex(index);
      });

      list.appendChild(btn);
    });

    this.shadow.replaceChildren(style, list);
  }

  private syncActiveSelection(): void {
    if (!this.shadow) {
      return;
    }
    const options = Array.from(this.shadow.querySelectorAll('[role="option"]'));
    options.forEach((option, index) => {
      const isActive = index === this.activeIndex;
      option.setAttribute("aria-selected", isActive ? "true" : "false");
      if (isActive) {
        option.classList.add("active");
      } else {
        option.classList.remove("active");
      }
    });
  }
}
