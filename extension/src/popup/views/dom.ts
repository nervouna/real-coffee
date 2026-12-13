import { formatTotpCode, formatTotpCountdown } from "../format.ts";
import type { TotpEntryState } from "../types.ts";

export interface ElementOptions {
  className?: string;
  id?: string;
  text?: string;
  attrs?: Record<string, string>;
  type?: string;
  value?: string;
  placeholder?: string;
  disabled?: boolean;
  checked?: boolean;
  onClick?: (event: MouseEvent) => void;
}

export function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  options: ElementOptions = {},
  children: Array<Node | string | null | undefined> = [],
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (options.className) {
    node.className = options.className;
  }
  if (options.id) {
    node.id = options.id;
  }
  if (options.text !== undefined) {
    node.textContent = options.text;
  }
  if (options.attrs) {
    for (const [key, val] of Object.entries(options.attrs)) {
      node.setAttribute(key, val);
    }
  }
  if (options.type && "type" in node) {
    (node as HTMLInputElement | HTMLButtonElement).type = options.type;
  }
  if (options.value !== undefined && "value" in node) {
    (node as HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement).value = options.value;
  }
  if (options.placeholder !== undefined && "placeholder" in node) {
    (node as HTMLInputElement | HTMLTextAreaElement).placeholder = options.placeholder;
  }
  if (options.disabled !== undefined && "disabled" in node) {
    (node as HTMLInputElement | HTMLButtonElement | HTMLSelectElement).disabled =
      options.disabled;
  }
  if (options.checked !== undefined && node instanceof HTMLInputElement) {
    node.checked = options.checked;
  }
  if (options.onClick) {
    const handler = options.onClick;
    node.addEventListener("click", (event) => handler(event as MouseEvent));
  }
  for (const child of children) {
    if (child === null || child === undefined) {
      continue;
    }
    if (typeof child === "string") {
      node.appendChild(document.createTextNode(child));
    } else {
      node.appendChild(child);
    }
  }
  return node;
}

export const ICON_NAMES = [
  "bean",
  "gear",
  "sync",
  "lock",
  "user",
  "key",
  "copy",
  "eye",
  "search",
  "plus",
  "back",
  "chev",
  "down",
  "ext",
  "refresh",
  "check",
  "finger",
  "star",
  "pencil",
] as const;

export type IconName = (typeof ICON_NAMES)[number];

export function icon(name: IconName): HTMLSpanElement {
  return el("span", {
    className: `icon icon-${name}`,
    attrs: { "aria-hidden": "true" },
  });
}

export function initialOf(text: string): string {
  const first = Array.from(text.trim())[0];
  return first ? first.toUpperCase() : "?";
}

export function iconButton(
  label: string,
  glyph: IconName,
  onClick: () => void,
  disabled = false,
): HTMLElement {
  return el(
    "button",
    {
      type: "button",
      className: "ib",
      attrs: { "aria-label": label, title: label },
      disabled,
      onClick,
    },
    [icon(glyph)],
  );
}

export function clearEl(node: Element): void {
  while (node.firstChild) {
    node.removeChild(node.firstChild);
  }
}

function createTotpRing(entry: TotpEntryState): SVGElement {
  const svgNs = "http://www.w3.org/2000/svg";
  const countdown = formatTotpCountdown(entry.remainingSeconds, entry.periodSeconds);
  const circumference = 2 * Math.PI * 10;

  const svg = document.createElementNS(svgNs, "svg");
  svg.setAttribute("class", "totp-ring");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");

  const track = document.createElementNS(svgNs, "circle");
  track.setAttribute("class", "totp-ring-track");
  track.setAttribute("cx", "12");
  track.setAttribute("cy", "12");
  track.setAttribute("r", "10");

  const progress = document.createElementNS(svgNs, "circle");
  progress.setAttribute("class", "totp-ring-progress");
  progress.setAttribute("cx", "12");
  progress.setAttribute("cy", "12");
  progress.setAttribute("r", "10");
  progress.setAttribute("stroke-dasharray", circumference.toFixed(2));
  progress.setAttribute("stroke-dashoffset", countdown.strokeDashoffset.toFixed(2));
  progress.setAttribute("data-totp-ring", entry.itemId);

  svg.appendChild(track);
  svg.appendChild(progress);
  return svg;
}

function createTotpDisplay(entry: TotpEntryState): HTMLElement {
  const countdown = formatTotpCountdown(entry.remainingSeconds, entry.periodSeconds);
  return el("div", { className: "totp-display" }, [
    createTotpRing(entry),
    el("span", {
      className: "totp-code",
      text: entry.code ? formatTotpCode(entry.code) : "--- ---",
      attrs: { "data-totp-code": entry.itemId },
    }),
    el("span", {
      className: "totp-seconds",
      text: countdown.secondsLabel,
      attrs: { "data-totp-seconds": entry.itemId },
    }),
  ]);
}

export function createDetailTotp(
  label: string,
  entry: TotpEntryState,
  onCopy: (itemId: string) => void,
): HTMLElement {
  const countdown = formatTotpCountdown(entry.remainingSeconds, entry.periodSeconds);
  return el("div", { className: "drow totp-detail", attrs: { "data-totp-item": entry.itemId } }, [
    el("div", { className: "meta" }, [
      el("div", { className: "k detail-label", text: label }),
      el("div", { className: "v mono big" }, [
        el("span", {
          className: "totp-code",
          text: entry.code ? formatTotpCode(entry.code) : "--- ---",
          attrs: { "data-totp-code": entry.itemId },
        }),
      ]),
    ]),
    el("span", {
      className: "totp-seconds",
      text: countdown.secondsLabel,
      attrs: { "data-totp-seconds": entry.itemId },
    }),
    createTotpRing(entry),
    iconButton("Copy TOTP", "copy", () => onCopy(entry.itemId)),
  ]);
}

export function createInlineTotp(
  entry: TotpEntryState,
  onCopy: (itemId: string) => void,
): HTMLElement {
  return el("div", { className: "totp-inline", attrs: { "data-totp-item": entry.itemId } }, [
    createTotpDisplay(entry),
    el("button", {
      type: "button",
      className: "ib",
      attrs: { "aria-label": "Copy TOTP", title: "Copy TOTP" },
      onClick: () => onCopy(entry.itemId),
    }, [icon("copy")]),
  ]);
}

export function updateTotpWidgetsInDom(
  root: ParentNode,
  totpByItemId: Record<string, TotpEntryState>,
): boolean {
  const containers = root.querySelectorAll<HTMLElement>("[data-totp-item]");
  if (containers.length === 0) {
    return false;
  }
  for (const container of containers) {
    const itemId = container.getAttribute("data-totp-item");
    if (!itemId) {
      return false;
    }
    const entry = totpByItemId[itemId];
    if (!entry) {
      return false;
    }
    const codeEl = container.querySelector<HTMLElement>("[data-totp-code]");
    const secEl = container.querySelector<HTMLElement>("[data-totp-seconds]");
    const ringEl = container.querySelector<SVGCircleElement>("[data-totp-ring]");
    const countdown = formatTotpCountdown(entry.remainingSeconds, entry.periodSeconds);
    if (codeEl) {
      codeEl.textContent = entry.code ? formatTotpCode(entry.code) : "--- ---";
    }
    if (secEl) {
      secEl.textContent = countdown.secondsLabel;
    }
    if (ringEl) {
      ringEl.setAttribute("stroke-dashoffset", countdown.strokeDashoffset.toFixed(2));
    }
  }
  return true;
}
