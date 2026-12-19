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

export interface CardField {
  id: number;
  kind: CardFieldKind;
}

export type CardMessage =
  | { type: "content:cardFields"; url: string }
  | { type: "content:fillCard"; url: string; fields: Array<CardField & { value: string }> };
