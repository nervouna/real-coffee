import type {
  ActiveVaultTransport,
  ApiKeyNote,
  ExtractedApiKeyField,
  VaultItem,
  VaultItemSummary,
  WeakPasswordReason,
} from "../shared/types.ts";
import type { ApiKeyViewData, VaultTypeFilter } from "./types.ts";

export function formatTransportLabel(transport: ActiveVaultTransport): string {
  return transport === "native" ? "Desktop Bridge (Touch ID)" : "Standalone WASM";
}

export function formatTotpCode(code: string): string {
  const clean = code.replace(/\s+/g, "");
  if (clean.length === 6) {
    return `${clean.slice(0, 3)} ${clean.slice(3)}`;
  }
  if (clean.length === 8) {
    return `${clean.slice(0, 4)} ${clean.slice(4)}`;
  }
  return clean;
}

export function formatTotpCountdown(
  remainingSeconds: number,
  periodSeconds: number,
): { secondsLabel: string; ratio: number; strokeDashoffset: number } {
  const safePeriod = periodSeconds > 0 ? periodSeconds : 30;
  const clamped = Math.max(0, Math.min(safePeriod, remainingSeconds));
  const ratio = clamped / safePeriod;
  const circumference = 2 * Math.PI * 10;
  return {
    secondsLabel: `${clamped}s`,
    ratio,
    strokeDashoffset: circumference * (1 - ratio),
  };
}

export function twoFactorProviderLabel(provider: number): string {
  switch (provider) {
    case 0:
      return "Authenticator App";
    case 1:
      return "Email";
    case 2:
      return "Duo";
    case 3:
      return "YubiKey";
    case 4:
      return "U2F";
    case 5:
      return "Remember";
    case 6:
      return "Organization Duo";
    case 7:
      return "WebAuthn";
    default:
      return `Provider ${provider}`;
  }
}

export function isWebUrl(url: string | null | undefined): boolean {
  if (!url) {
    return false;
  }
  try {
    const parsed = new URL(url);
    return parsed.protocol === "http:" || parsed.protocol === "https:";
  } catch {
    return false;
  }
}

function normalizeFieldKey(name: string): string {
  return name.toLowerCase().replace(/[^a-z0-9]/g, "");
}

function isProviderFieldName(name: string): boolean {
  const norm = normalizeFieldKey(name);
  return (
    norm === "provider" ||
    norm === "baseurl" ||
    norm === "providerbaseurl" ||
    norm === "endpoint" ||
    norm === "apiurl" ||
    norm === "url"
  );
}

function isHeaderFieldName(name: string): boolean {
  const norm = normalizeFieldKey(name);
  return norm === "header" || norm === "authheader" || norm === "httpheader";
}

export function extractApiKeyView(
  item: VaultItem,
  apiKeyNote: ApiKeyNote | null,
): ApiKeyViewData | null {
  if (!apiKeyNote) {
    return null;
  }
  const primarySecret =
    apiKeyNote.fields.find((f) => f.isSecret && f.source === "customFieldHidden") ??
    apiKeyNote.fields.find((f) => f.isSecret) ??
    null;

  let providerBaseUrl: string | null = null;
  let header: string | null = null;
  const extraFields: ExtractedApiKeyField[] = [];

  for (const field of apiKeyNote.fields) {
    if (primarySecret && field === primarySecret) {
      continue;
    }
    if (!providerBaseUrl && !field.isSecret && isProviderFieldName(field.name)) {
      providerBaseUrl = field.value;
      continue;
    }
    if (!header && !field.isSecret && isHeaderFieldName(field.name)) {
      header = field.value;
      continue;
    }
    extraFields.push(field);
  }

  return {
    itemId: item.id,
    name: item.name,
    providerBaseUrl,
    header,
    primarySecret,
    extraFields,
    notes: item.notes,
  };
}

export function filterVaultItems(
  items: readonly VaultItemSummary[],
  typeFilter: VaultTypeFilter,
  folderFilter: string | null,
  apiKeyItemIds: ReadonlySet<string>,
): VaultItemSummary[] {
  return items.filter((item) => {
    if (folderFilter !== null && item.folderId !== folderFilter) {
      return false;
    }
    if (typeFilter === "all") {
      return true;
    }
    if (typeFilter === "login") {
      return item.cipherType === "login";
    }
    if (typeFilter === "apiKey") {
      return item.cipherType === "secureNote" && apiKeyItemIds.has(item.id);
    }
    if (typeFilter === "secureNote") {
      return item.cipherType === "secureNote";
    }
    return true;
  });
}

export function formatWeakReasons(reasons: readonly WeakPasswordReason[]): string {
  const labels: Record<WeakPasswordReason, string> = {
    empty: "Empty",
    tooShort: "Too short",
    commonPassword: "Common password",
    lowEntropy: "Low entropy",
    repeatedOrSequential: "Repeated/sequential",
  };
  return reasons.map((r) => labels[r]).join(", ");
}

export function formatUriHost(uri: string | null | undefined): string {
  if (!uri) {
    return "";
  }
  try {
    return new URL(uri).host || uri;
  } catch {
    return uri;
  }
}
