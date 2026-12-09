import type {
  ActiveVaultTransport,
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
      return item.cipherType === "login";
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
