export const REAL_COFFEE_HOST_ATTR = "data-real-coffee-ui";

export function attachIsolatedShadow(host: HTMLElement): ShadowRoot {
  return host.attachShadow({ mode: "closed" });
}

export const HOST_SHIELD_STYLES: Readonly<Record<string, string>> = {
  position: "fixed",
  "z-index": "2147483647",
  opacity: "1",
  visibility: "visible",
  display: "block",
  "pointer-events": "auto",
  transform: "none",
};

export function applyHostShield(
  host: HTMLElement,
  extra: Readonly<Record<string, string>> = {},
): void {
  const styles = { ...HOST_SHIELD_STYLES, ...extra };
  for (const [name, value] of Object.entries(styles)) {
    host.style.setProperty(name, value, "important");
  }
}

export function isHostVisible(host: HTMLElement | null): boolean {
  if (!host || !host.isConnected) {
    return false;
  }
  if (typeof globalThis.getComputedStyle !== "function") {
    return true;
  }
  const computed = globalThis.getComputedStyle(host);
  return (
    computed.display !== "none" &&
    computed.visibility !== "hidden" &&
    computed.visibility !== "collapse" &&
    Number.parseFloat(computed.opacity || "1") > 0 &&
    computed.pointerEvents !== "none"
  );
}

export function isOwnUiElement(node: Node | null): boolean {
  let cur: Node | null = node;
  while (cur) {
    if (cur instanceof Element && cur.hasAttribute(REAL_COFFEE_HOST_ATTR)) {
      return true;
    }
    cur = cur.parentNode;
  }
  return false;
}

export interface ShadowToastOptions {
  durationMs?: number;
}

export class ShadowToast {
  private readonly doc: Document;
  private readonly durationMs: number;
  private host: HTMLElement | null = null;
  private shadow: ShadowRoot | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private currentMessage: string | null = null;

  constructor(doc: Document, options: ShadowToastOptions = {}) {
    this.doc = doc;
    this.durationMs = options.durationMs ?? 3000;
  }

  show(message: string): void {
    this.clearTimer();
    this.currentMessage = message;
    this.ensureMounted();
    if (!this.shadow) {
      return;
    }

    const style = this.doc.createElement("style");
    style.textContent = [
      ":host { all: initial; position: fixed; right: 16px; bottom: 16px; z-index: 2147483647; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; }",
      ".rc-toast { background: #1c1917; color: #fafaf9; border: 1px solid #44403c; border-radius: 8px; padding: 10px 14px; font-size: 13px; line-height: 1.4; box-shadow: 0 8px 24px rgba(0, 0, 0, 0.28); display: flex; align-items: center; gap: 8px; }",
      ".rc-dot { width: 8px; height: 8px; border-radius: 999px; background: #d97706; flex-shrink: 0; }",
    ].join(" ");

    const box = this.doc.createElement("div");
    box.className = "rc-toast";
    box.setAttribute("role", "status");
    box.setAttribute("aria-live", "polite");

    const dot = this.doc.createElement("span");
    dot.className = "rc-dot";

    const text = this.doc.createElement("span");
    text.textContent = message;

    box.appendChild(dot);
    box.appendChild(text);
    this.shadow.replaceChildren(style, box);

    this.timer = setTimeout(() => {
      this.hide();
    }, this.durationMs);
    if (typeof this.timer === "object" && this.timer !== null && "unref" in this.timer) {
      (this.timer as { unref?: () => void }).unref?.();
    }
  }

  hide(): void {
    this.clearTimer();
    this.currentMessage = null;
    if (this.host) {
      this.host.remove();
      this.host = null;
      this.shadow = null;
    }
  }

  getHostElement(): HTMLElement | null {
    return this.host;
  }

  getShadowRoot(): ShadowRoot | null {
    return this.shadow;
  }

  getMessage(): string | null {
    return this.currentMessage;
  }

  destroy(): void {
    this.hide();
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
    host.setAttribute(REAL_COFFEE_HOST_ATTR, "toast");
    applyHostShield(host, { right: "16px", bottom: "16px" });
    const shadow = attachIsolatedShadow(host);
    mountTarget.appendChild(host);
    this.host = host;
    this.shadow = shadow;
  }

  private clearTimer(): void {
    if (this.timer !== null) {
      clearTimeout(this.timer);
      this.timer = null;
    }
  }
}
