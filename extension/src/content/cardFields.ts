import { CARD_FIELD_KINDS, type CardFieldKind } from "../shared/card.ts";
import { authenticationHint } from "./authFields.ts";

export type CardControl = HTMLInputElement | HTMLSelectElement;

const otherCard = /\b(?:gift|loyalty|membership|library|insurance|identity|id) ?card\b/;
const loginField = /\b(?:login|otp|totp|mfa|2fa|one ?time|password|captcha|passcode)\b/;
const numberMask = /^(?:[\d*•#x]{4}[\s-]){3}[\d*•#x]{4}$/i;
const hints: Array<[CardFieldKind, RegExp]> = [
  ["cc-number", /\b(?:(?:card|cc) ?(?:number|num|no|pan)|number on card)\b/],
  ["cc-name", /\b(?:name on (?:the )?card|(?:card|cc) ?(?:holder|name))\b/],
  ["cc-type", /\b(?:card|cc) ?(?:type|brand|network)\b/],
  ["cc-csc", /\b(?:(?:card|cc) ?)?(?:cvv2?|cvc2?|csc|security ?code|card ?verification ?code)\b/],
  ["cc-exp", /\bmm ?yy(?:yy)?\b/],
  ["cc-exp-month", /\b(?:exp(?:iry|iration)?|cc|card) ?(?:month|mm)\b/],
  ["cc-exp-year", /\b(?:exp(?:iry|iration)?|cc|card) ?(?:year|yy(?:yy)?)\b/],
  ["cc-exp", /\b(?:(?:card|cc) ?exp(?:iry|iration)?|exp(?:iry|iration|ires?)|exp ?date)\b/],
];

function normalizeHint(text: string): string {
  return text.replace(/([a-z])([A-Z])/g, "$1 $2").toLowerCase().replace(/[^a-z0-9]+/g, " ");
}

export function cardFieldKind(control: CardControl): CardFieldKind | null {
  const autocomplete = control.getAttribute("autocomplete")?.trim().toLowerCase();
  if (autocomplete && autocomplete !== "on" && autocomplete !== "off") {
    const token = autocomplete.replace(/^(?:section-\S+\s+)?(?:(?:billing|shipping)\s+)?/, "");
    return CARD_FIELD_KINDS.find((kind) => token === kind) ?? null;
  }
  if (control instanceof HTMLInputElement && authenticationHint(control)) {
    return null;
  }
  const placeholder = control.getAttribute("placeholder") ?? "";
  const metadata = [
    control.getAttribute("name") ?? "",
    control.id,
    placeholder,
    control.getAttribute("aria-label") ?? "",
    ...Array.from(control.labels ?? [], (label) => label.textContent),
  ].filter(Boolean).map(normalizeHint);
  if (metadata.some((text) => otherCard.test(text) || loginField.test(text))) {
    return null;
  }
  for (const text of metadata) {
    for (const [kind, pattern] of hints) {
      if (pattern.test(text)) {
        return kind;
      }
    }
  }
  return numberMask.test(placeholder) ? "cc-number" : null;
}
