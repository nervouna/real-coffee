import type {
  ActiveVaultTransport,
  CipherType,
  VaultField,
  VaultItem,
  VaultItemSummary,
  WeakPasswordReason,
} from "../shared/types.ts";
import type { VaultTypeFilter } from "./types.ts";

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

export function filterVaultItems(
  items: readonly VaultItemSummary[],
  typeFilter: VaultTypeFilter,
  folderFilter: string | null,
): VaultItemSummary[] {
  return items.filter((item) => {
    if (folderFilter !== null && item.folderId !== folderFilter) {
      return false;
    }
    if (typeFilter === "all") {
      return true;
    }
    if (typeFilter === "login") {
      return item.cipherType === "login" && item.isApiCredential !== true;
    }
    if (typeFilter === "apiCredential") {
      return item.isApiCredential === true;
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

export const API_CREDENTIAL_MARKER_FIELD = "Real Coffee kind";
export const API_CREDENTIAL_EXPIRES_FIELD = "Expires";
const EXPIRY_NOTE_WINDOW_DAYS = 30;

export function itemTypeLabel(item: {
  cipherType: CipherType;
  isApiCredential?: boolean;
}): string {
  if (item.isApiCredential === true) {
    return "API Credential";
  }
  if (item.cipherType === "login") {
    return "Login";
  }
  if (item.cipherType === "secureNote") {
    return "Note";
  }
  return item.cipherType;
}

function daysUntil(expiry: string, today: Date): number | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(expiry);
  if (!match) {
    return null;
  }
  const target = Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3]));
  const start = Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate());
  return Math.round((target - start) / 86_400_000);
}

export function expiryRowText(expiry: string, today: Date = new Date()): string {
  const days = daysUntil(expiry, today);
  if (days === null) {
    return expiry;
  }
  if (days < 0) {
    return "Expired";
  }
  if (days === 0) {
    return "Expires today";
  }
  if (days === 1) {
    return "Expires in 1 day";
  }
  return `Expires in ${days} days`;
}

export function expiryDueText(expiry: string, today: Date = new Date()): string | null {
  const days = daysUntil(expiry, today);
  if (days === null || days > EXPIRY_NOTE_WINDOW_DAYS) {
    return null;
  }
  return expiryRowText(expiry, today);
}

export function apiCredentialDetailFields(item: VaultItem): Array<{ field: VaultField; index: number }> {
  const indexed = item.fields.map((field, index) => ({ field, index }));
  if (item.isApiCredential !== true) {
    return indexed;
  }
  let hidExpires = item.apiCredentialExpiry == null;
  return indexed.filter(({ field }) => {
    if (field.name === API_CREDENTIAL_MARKER_FIELD && field.fieldType === "text") {
      return false;
    }
    if (
      !hidExpires &&
      field.fieldType === "text" &&
      field.name?.toLowerCase() === API_CREDENTIAL_EXPIRES_FIELD.toLowerCase()
    ) {
      hidExpires = true;
      return false;
    }
    return true;
  });
}
