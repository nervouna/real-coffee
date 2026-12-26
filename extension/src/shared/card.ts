export const CARD_FIELD_KINDS = [
  "cc-number",
  "cc-exp",
  "cc-exp-month",
  "cc-exp-year",
  "cc-csc",
  "cc-name",
  "cc-type",
] as const;

export type CardFieldKind = (typeof CARD_FIELD_KINDS)[number];

export function cardOrigin(url: string): string | null {
  try {
    const parsed = new URL(url);
    if (
      (parsed.protocol !== "https:" && parsed.protocol !== "http:") ||
      parsed.username || parsed.password || parsed.href !== url || parsed.origin === "null"
    ) {
      return null;
    }
    return parsed.origin;
  } catch {
    return null;
  }
}

export interface CardField {
  id: number;
  kind: CardFieldKind;
}

export interface CardValue extends CardField {
  value: string;
}

export interface CardSuggestion {
  name: string;
  lastFour: string | null;
  reprompt?: true;
}

export type CardPrompt =
  | { topOrigin: string; cards: CardSuggestion[] }
  | { topOrigin: string; origins: string[] };

export type InlineCardMessage =
  | { type: "content:inlineCardFields"; url: string; anchor?: CardField }
  | { type: "content:inlineCard"; url: string; delivery: string };

export type CardMessage =
  | { type: "content:cardFields"; url: string }
  | { type: "content:fillCard"; url: string; fields: CardValue[] };
