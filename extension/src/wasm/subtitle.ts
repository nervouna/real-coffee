import { requiresReprompt, type VaultItem } from "../shared/types.ts";

const LINE_BREAK = /\r\n|[\n\r\u0085\u2028\u2029]/;

function clean(value: string | null | undefined): string | null {
  const trimmed = value?.trim();
  return trimmed ? trimmed : null;
}

function first(values: Array<string | null | undefined>): string | null {
  for (const value of values) {
    const cleaned = clean(value);
    if (cleaned !== null) {
      return cleaned;
    }
  }
  return null;
}

function kindValues(item: VaultItem): Array<string | null | undefined> {
  switch (item.cipherType) {
    case "login":
      return [item.login?.username, ...(item.login?.uris ?? []).map((entry) => entry.uri)];
    case "card":
      return [item.card?.cardholderName, item.card?.brand];
    case "identity": {
      const fullName = [item.identity?.firstName, item.identity?.lastName]
        .map(clean)
        .filter((part): part is string => part !== null)
        .join(" ");
      return [fullName, item.identity?.email];
    }
    default:
      return [];
  }
}

export function vaultItemSubtitle(item: VaultItem): string | null {
  if (item.cipherType.startsWith("other:")) {
    return null;
  }
  if (requiresReprompt(item)) {
    return first(kindValues(item));
  }
  return first([
    ...kindValues(item),
    first((item.notes ?? "").split(LINE_BREAK)),
    first(item.fields.filter((field) => field.fieldType === "text").map((field) => field.value)),
  ]);
}
