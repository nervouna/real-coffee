import { cardOrigin, type CardField, type CardFieldKind, type CardMessage, type InlineCardMessage } from "../shared/card.ts";
import { cardFieldKind, type CardControl } from "./cardFields.ts";
import { setNativeInputValue, type RuntimeSender } from "./filler.ts";
import { isElementVisible, isSearchInput } from "./formDetector.ts";

interface Target extends CardField {
  control: CardControl;
}

const controlIds = new WeakMap<CardControl, number>();
let nextId = 1;

function eligibleKind(control: CardControl): CardFieldKind | null {
  if (
    !control.isConnected || control.disabled || control.matches?.(":disabled") ||
    control.closest("[inert]") || !isElementVisible(control)
  ) {
    return null;
  }
  const doc = control.ownerDocument;
  if (doc.elementFromPoint) {
    const rect = control.getBoundingClientRect();
    const hit = doc.elementFromPoint(rect.left + rect.width / 2, rect.top + rect.height / 2);
    if (hit !== control) {
      return null;
    }
  }
  const kind = cardFieldKind(control);
  if (!kind) {
    return null;
  }
  if (!(control instanceof HTMLInputElement)) {
    return kind === "cc-exp-month" || kind === "cc-exp-year" || kind === "cc-type" ? kind : null;
  }
  if (control.readOnly || isSearchInput(control)) {
    return null;
  }
  switch (control.type) {
    case "text":
    case "tel":
    case "number":
      return kind;
    case "month":
      return kind === "cc-exp" ? kind : null;
    case "password":
      return kind === "cc-csc" || kind === "cc-number" ? kind : null;
    default:
      return null;
  }
}

export function cardField(control: CardControl): CardField | null {
  const kind = eligibleKind(control);
  if (!kind) {
    return null;
  }
  let id = controlIds.get(control);
  if (!id) {
    id = nextId++;
    controlIds.set(control, id);
  }
  return { id, kind };
}

async function visibleTargets(doc: Document): Promise<Target[]> {
  const targets: Target[] = [];
  for (const control of doc.querySelectorAll<CardControl>("input, select")) {
    const field = cardField(control);
    if (field) {
      targets.push({ control, ...field });
    }
  }
  if (!targets.length || typeof IntersectionObserver === "undefined") {
    return [];
  }
  return new Promise((resolve) => {
    const options = { trackVisibility: true, delay: 100, threshold: 0.5 };
    const visible = new Set<Element>();
    const pending = new Set<Element>(targets.map(({ control }) => control));
    const observer = new IntersectionObserver((entries) => {
      for (const entry of entries) {
        pending.delete(entry.target);
        if (
          entry.isIntersecting && entry.intersectionRatio >= options.threshold &&
          "isVisible" in entry && entry.isVisible === true
        ) {
          visible.add(entry.target);
        } else {
          visible.delete(entry.target);
        }
      }
      if (!pending.size) {
        clearTimeout(timeout);
        observer.disconnect();
        resolve(targets.filter(({ control }) => visible.has(control)));
      }
    }, options);
    const timeout = setTimeout(() => {
      observer.disconnect();
      resolve([]);
    }, 1000);
    for (const target of targets) {
      observer.observe(target.control);
    }
  });
}

function brandKey(text: string): string {
  const name = text.toLowerCase().replace(/[\s-]/g, "");
  if (name === "americanexpress") {
    return "amex";
  }
  return name === "mastercard" ? "mc" : name;
}

const monthNames = [
  "january", "february", "march", "april", "may", "june",
  "july", "august", "september", "october", "november", "december",
];

function optionKey(option: HTMLOptionElement): string {
  return option.getAttribute("value") ?? option.textContent.trim();
}

function optionMatches(kind: CardFieldKind, value: string, text: string): boolean {
  if (kind === "cc-type") {
    return brandKey(value) === brandKey(text);
  }
  if (kind === "cc-exp-year") {
    return text === value || text === value.slice(-2);
  }
  const month = monthNames[Number(value) - 1];
  const parts = text.toLowerCase().match(/\p{L}+|\d+/gu) ?? [];
  return parts.length > 0 && parts.every((part) =>
    part.padStart(2, "0") === value || part === month || part === month?.slice(0, 3),
  );
}

function matchingOption(control: HTMLSelectElement, kind: CardFieldKind, value: string): string | null {
  const options = Array.from(control.querySelectorAll("option"));
  let monthKey: string | null = null;
  for (const option of options) {
    if (option.disabled || option.closest("optgroup[disabled]")) {
      continue;
    }
    const label = option.getAttribute("label")?.trim() || option.textContent.trim();
    const key = optionKey(option);
    if (!key) {
      continue;
    }
    if (kind !== "cc-exp-month") {
      if (optionMatches(kind, value, key) || optionMatches(kind, value, label)) {
        return key;
      }
      continue;
    }
    if (!optionMatches(kind, value, label)) {
      continue;
    }
    if (monthKey !== null) {
      return null;
    }
    monthKey = key;
  }
  if (monthKey && options.filter((option) => optionKey(option) === monthKey).length === 1) {
    return monthKey;
  }
  return null;
}

function fieldValue({ control, kind }: Target, value: string): string | null {
  if (!(control instanceof HTMLInputElement)) {
    return matchingOption(control, kind, value);
  }
  if (kind !== "cc-exp" && kind !== "cc-exp-year") {
    return value;
  }
  const limit = Number(control.getAttribute("maxlength"));
  const hint = [
    control.placeholder,
    control.getAttribute("aria-label"),
    ...Array.from(control.labels ?? [], (label) => label.textContent),
  ].join(" ").toLowerCase();
  if (kind === "cc-exp-year") {
    return limit === 2 || /\byy\b/.test(hint) ? value.slice(-2) : value;
  }
  const month = value.slice(0, 2);
  const year = value.slice(-4);
  if (control.type === "month") {
    return year + "-" + month;
  }
  const mask = hint.match(/\bmm\s*([/-]?)\s*(yyyy|yy)\b/);
  const compact = limit === 4 || limit === 6 || control.type === "number";
  const fullYear = mask ? mask[2] === "yyyy" : limit === 6 || limit === 7;
  const separator = compact ? "" : mask?.[1] ?? "/";
  return month + separator + (fullYear ? year : year.slice(-2));
}

function acceptedValue(kind: CardFieldKind, expected: string, actual: string): boolean {
  if (kind === "cc-number" || kind === "cc-exp") {
    return expected.replace(/[\s/-]/g, "") === actual.replace(/[\s/-]/g, "");
  }
  return expected === actual;
}

export async function handleCardMessage(doc: Document, message: CardMessage | InlineCardMessage, send: RuntimeSender) {
  const origin = cardOrigin(message.url);
  const current = () => origin !== null && doc.defaultView?.origin === origin &&
    doc.visibilityState === "visible" && doc.location.href === message.url;
  if (!current()) {
    return null;
  }
  const targets = await visibleTargets(doc);
  if (!current()) {
    return null;
  }
  const visible = targets.filter(({ control, kind }) => control.ownerDocument === doc && eligibleKind(control) === kind);
  if (message.type === "content:inlineCardFields" && message.anchor) {
    const { id, kind } = message.anchor;
    const focused = visible.find((target) => target.control === doc.activeElement);
    if (!doc.hasFocus() || focused?.id !== id || focused.kind !== kind) {
      return null;
    }
  }
  const fields = visible.map(({ id, kind }) => ({ id, kind }));
  if (message.type === "content:cardFields" || message.type === "content:inlineCardFields") {
    return fields;
  }
  let values;
  if (message.type === "content:inlineCard") {
    const answer = await send({ type: "vault:receiveInlineCard", delivery: message.delivery, fields });
    if (!answer.ok) {
      return 0;
    }
    values = answer.result;
  } else {
    const status = await send({ type: "vault:getStatus" });
    if (!status.ok || status.result.status !== "unlocked") {
      return 0;
    }
    values = message.fields;
  }
  let filled = 0;
  for (const target of visible) {
    const { id, kind, control } = target;
    const field = values.find((entry) => entry.id === id && entry.kind === kind);
    if (!field || !current() || control.ownerDocument !== doc || eligibleKind(control) !== kind) {
      continue;
    }
    const value = fieldValue(target, field.value);
    if (value) {
      setNativeInputValue(control, value);
      if (control.value && (message.type !== "content:inlineCard" || acceptedValue(kind, value, control.value))) {
        filled++;
      }
    }
  }
  return filled;
}
