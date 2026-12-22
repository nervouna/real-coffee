import {
  DEFAULT_SETTINGS,
  VaultError,
  type ExtensionSettings,
  type VaultFido2Credential,
  type VaultItem,
  type VaultStatus,
} from "../shared/types.ts";
import { REPROMPT_PAGE_PATH } from "./repromptVerification.ts";

export interface SenderLike {
  id?: string;
  url?: string;
  origin?: string;
  frameId?: number;
  tab?: { id?: number };
  documentId?: unknown;
}

export interface RuntimeIdentity {
  id: string;
  baseUrl: string;
}

export interface ContentCaller {
  kind: "content";
  tabId: number;
  frameId: number;
  url: string;
  origin: string;
  documentId?: string;
}

export interface RepromptPageCaller {
  kind: "repromptPage";
}

export type Caller = { kind: "privileged" } | RepromptPageCaller | ContentCaller;

export const TOTP_PLACEHOLDER = "redacted";

export const CONTENT_ALLOWED_TYPES: ReadonlySet<string> = new Set([
  "vault:getStatus",
  "vault:getSettings",
  "vault:unlockWithBiometrics",
  "vault:requestQuickFill",
  "vault:inlineCards",
  "vault:chooseInlineCard",
  "vault:receiveInlineCard",
  "vault:listItemsForUri",
  "vault:listPasskeyTargets",
  "vault:getItem",
  "vault:generateTotp",
  "vault:createItem",
  "vault:updateItem",
  "vault:listPasskeysForRp",
  "vault:createPasskey",
  "vault:assertPasskey",
  "vault:getCapturePolicy",
  "vault:stashCapture",
  "vault:takeCapture",
  "vault:discardCapture",
  "clipboard:copy",
]);

export const REPROMPT_PAGE_ALLOWED_TYPES: ReadonlySet<string> = new Set([
  "vault:submitRepromptVerification",
  "vault:describeRepromptCeremony",
]);

export function defaultRuntimeIdentity(): RuntimeIdentity | undefined {
  if (typeof chrome === "undefined" || !chrome.runtime?.id) {
    return undefined;
  }
  return { id: chrome.runtime.id, baseUrl: chrome.runtime.getURL("") };
}

export function parseWebUrl(value: unknown): URL | null {
  if (typeof value !== "string" || !value) {
    return null;
  }
  try {
    const parsed = new URL(value);
    if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
      return null;
    }
    if (parsed.origin === "null") {
      return null;
    }
    return parsed;
  } catch {
    return null;
  }
}

function isRepromptPageUrl(value: unknown, identity: RuntimeIdentity): boolean {
  if (typeof value !== "string" || !identity.baseUrl) {
    return false;
  }
  try {
    const parsed = new URL(value);
    const base = new URL(identity.baseUrl);
    return (
      parsed.protocol === base.protocol &&
      parsed.host === base.host &&
      parsed.username === "" &&
      parsed.password === "" &&
      parsed.pathname === `/${REPROMPT_PAGE_PATH}`
    );
  } catch {
    return false;
  }
}

export function classifySender(
  sender: SenderLike,
  identity: RuntimeIdentity | undefined,
): Caller | null {
  if (!sender || typeof sender !== "object" || !identity || sender.id !== identity.id) {
    return null;
  }
  if (isRepromptPageUrl(sender.url, identity)) {
    return { kind: "repromptPage" };
  }
  if (sender.tab) {
    const tabId = sender.tab.id;
    const parsed = parseWebUrl(sender.url);
    if (typeof tabId !== "number" || !parsed) {
      return null;
    }
    if (sender.origin !== parsed.origin) {
      return null;
    }
    const caller: ContentCaller = {
      kind: "content",
      tabId,
      frameId: typeof sender.frameId === "number" ? sender.frameId : 0,
      url: parsed.href,
      origin: parsed.origin,
    };
    if (typeof sender.documentId === "string" && sender.documentId.length > 0) {
      caller.documentId = sender.documentId;
    }
    return caller;
  }
  if (typeof sender.url === "string" && identity.baseUrl && sender.url.startsWith(identity.baseUrl)) {
    return { kind: "privileged" };
  }
  return null;
}

export function assertSameOrigin(caller: ContentCaller, value: unknown, label: string): void {
  const parsed = parseWebUrl(value);
  if (!parsed || parsed.origin !== caller.origin) {
    throw new VaultError("forbidden", `${label} does not match the requesting frame`);
  }
}

export function sanitizeStatus(status: VaultStatus): VaultStatus {
  return {
    ...status,
    email: null,
    baseUrl: null,
    lastSyncAt: null,
    version: null,
  };
}

export function sanitizeSettings(settings: ExtensionSettings): ExtensionSettings {
  return {
    ...DEFAULT_SETTINGS,
    defaultUriMatchMode: settings.defaultUriMatchMode,
    autofillOnPageLoad: settings.autofillOnPageLoad,
    showInlineMenu: settings.showInlineMenu,
    askToSaveLogins: settings.askToSaveLogins,
  };
}

function stripFido2(credential: VaultFido2Credential): VaultFido2Credential {
  const { keyValue: _keyValue, ...rest } = credential;
  return rest as VaultFido2Credential;
}

export function toFillItem(item: VaultItem): VaultItem {
  const login = item.login;
  return {
    id: item.id,
    organizationId: item.organizationId,
    folderId: item.folderId,
    cipherType: item.cipherType,
    name: item.name,
    notes: null,
    favorite: item.favorite,
    reprompt: item.reprompt,
    fields: [],
    login: login
      ? {
          username: login.username,
          password: login.password,
          totp: login.totp ? TOTP_PLACEHOLDER : null,
          uris: login.uris,
          passwordRevisionDate: login.passwordRevisionDate ?? null,
          fido2Credentials: (login.fido2Credentials ?? []).map(stripFido2),
        }
      : null,
    secureNote: null,
    card: null,
    identity: null,
    totpCode: item.totpCode ?? null,
    revisionDate: item.revisionDate,
    creationDate: item.creationDate,
    deletedDate: item.deletedDate,
  };
}
