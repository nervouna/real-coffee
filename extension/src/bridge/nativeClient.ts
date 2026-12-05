import { safeErrorMessage } from "../shared/redact.ts";
import {
  VaultError,
  type ActiveVaultTransport,
  type NewVaultItem,
  type PasskeyAssertParams,
  type PasskeyAssertResult,
  type PasskeyCreateParams,
  type PasskeyCreateResult,
  type PasskeyListParams,
  type PasskeySummary,
  type PassphraseOptions,
  type PasswordOptions,
  type SyncResult,
  type TotpCode,
  type UpdateVaultItem,
  type UriMatchMode,
  type VaultErrorCode,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../shared/types.ts";

export const NATIVE_HOST_NAME = "io.damao.realcoffee";

const DEFAULT_TIMEOUT_MS = 5000;
const PING_TIMEOUT_MS = 1500;
const INTERACTIVE_TIMEOUT_MS = 60000;

export type SendNativeMessageFn = (application: string, message: object) => Promise<unknown>;

export interface NativeVaultStatusRaw {
  status: "signedOut" | "locked" | "unlocked";
  email: string | null;
  baseUrl: string | null;
  canUnlockWithBiometrics: boolean;
  lastSyncAt: string | null;
  version: string;
}

interface NativeResponseEnvelope {
  id: string | number | null;
  ok: boolean;
  result?: unknown;
  error?: {
    code?: string;
    message?: string;
  };
}

export interface NativeClientOptions {
  hostName?: string;
  timeoutMs?: number;
  pingTimeoutMs?: number;
  interactiveTimeoutMs?: number;
  sendNativeMessage?: SendNativeMessageFn;
}

const KNOWN_NATIVE_ERROR_CODES = new Set<VaultErrorCode>([
  "notSignedIn",
  "locked",
  "biometricsCancelled",
  "biometricsUnavailable",
  "authFailed",
  "invalidRequest",
  "notFound",
  "networkError",
  "syncInProgress",
  "conflict",
  "internalError",
]);

function mapNativeErrorCode(code: string | undefined): VaultErrorCode {
  if (code && KNOWN_NATIVE_ERROR_CODES.has(code as VaultErrorCode)) {
    return code as VaultErrorCode;
  }
  return "internalError";
}

function isHostUnavailableError(message: string): boolean {
  const lower = message.toLowerCase();
  return (
    lower.includes("native messaging host") ||
    lower.includes("host has exited") ||
    lower.includes("not found") ||
    lower.includes("forbidden") ||
    lower.includes("disconnected") ||
    lower.includes("timed out") ||
    lower.includes("unavailable")
  );
}

function defaultSendNativeMessage(): SendNativeMessageFn | null {
  if (
    typeof chrome !== "undefined" &&
    chrome.runtime &&
    typeof chrome.runtime.sendNativeMessage === "function"
  ) {
    return (application, message) => chrome.runtime.sendNativeMessage(application, message);
  }
  return null;
}

function collectNewItemSecrets(item: NewVaultItem): string[] {
  const secrets: string[] = [];
  if (item.notes) {
    secrets.push(item.notes);
  }
  if (item.login?.password) {
    secrets.push(item.login.password);
  }
  if (item.login?.totp) {
    secrets.push(item.login.totp);
  }
  if (item.card?.number) {
    secrets.push(item.card.number);
  }
  if (item.card?.code) {
    secrets.push(item.card.code);
  }
  if (item.identity?.ssn) {
    secrets.push(item.identity.ssn);
  }
  for (const field of item.fields ?? []) {
    if (field.fieldType === "hidden" && field.value) {
      secrets.push(field.value);
    }
  }
  return secrets;
}

function collectUpdateItemSecrets(item: UpdateVaultItem): string[] {
  const secrets: string[] = [];
  if (item.notes) {
    secrets.push(item.notes);
  }
  if (item.login?.password) {
    secrets.push(item.login.password);
  }
  if (item.login?.totp) {
    secrets.push(item.login.totp);
  }
  if (item.card?.number) {
    secrets.push(item.card.number);
  }
  if (item.card?.code) {
    secrets.push(item.card.code);
  }
  if (item.identity?.ssn) {
    secrets.push(item.identity.ssn);
  }
  for (const field of item.fields ?? []) {
    if (field.fieldType === "hidden" && field.value) {
      secrets.push(field.value);
    }
  }
  return secrets;
}

export function toVaultStatus(
  raw: NativeVaultStatusRaw,
  transport: ActiveVaultTransport = "native",
  nativeAvailable = true,
): VaultStatus {
  return {
    status: raw.status,
    transport,
    nativeAvailable,
    email: raw.email ?? null,
    baseUrl: raw.baseUrl ?? null,
    canUnlockWithBiometrics: Boolean(raw.canUnlockWithBiometrics),
    lastSyncAt: raw.lastSyncAt ?? null,
    version: raw.version ?? null,
  };
}

export class NativeClient {
  private readonly hostName: string;
  private readonly timeoutMs: number;
  private readonly pingTimeoutMs: number;
  private readonly interactiveTimeoutMs: number;
  private readonly customSender: SendNativeMessageFn | undefined;
  private nextId = 1;

  constructor(options: NativeClientOptions = {}) {
    this.hostName = options.hostName ?? NATIVE_HOST_NAME;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.pingTimeoutMs = options.pingTimeoutMs ?? Math.min(this.timeoutMs, PING_TIMEOUT_MS);
    this.interactiveTimeoutMs = options.interactiveTimeoutMs ?? INTERACTIVE_TIMEOUT_MS;
    this.customSender = options.sendNativeMessage;
  }

  private async call<TResult>(
    method: string,
    params: Record<string, unknown> | undefined,
    timeoutMs: number,
    extraSecrets: readonly string[] = [],
  ): Promise<TResult> {
    const sender = this.customSender ?? defaultSendNativeMessage();
    if (!sender) {
      throw new VaultError("nativeUnavailable", "Chrome nativeMessaging API is unavailable");
    }

    const id = `rc-${this.nextId++}`;
    const payload = params === undefined ? { id, method } : { id, method, params };

    let timer: ReturnType<typeof setTimeout> | undefined;
    let rawResponse: unknown;
    try {
      const timeoutPromise = new Promise<never>((_resolve, reject) => {
        timer = setTimeout(() => {
          reject(new Error(`Native messaging request timed out after ${timeoutMs}ms`));
        }, timeoutMs);
      });
      rawResponse = await Promise.race([sender(this.hostName, payload), timeoutPromise]);
    } catch (error) {
      const message = safeErrorMessage(error, extraSecrets);
      if (isHostUnavailableError(message)) {
        throw new VaultError("nativeUnavailable", message, extraSecrets);
      }
      throw new VaultError("nativeUnavailable", `Native host error: ${message}`, extraSecrets);
    } finally {
      if (timer !== undefined) {
        clearTimeout(timer);
      }
    }

    if (!rawResponse || typeof rawResponse !== "object") {
      throw new VaultError("nativeUnavailable", "Native messaging host returned empty response");
    }

    const envelope = rawResponse as NativeResponseEnvelope;
    if (typeof envelope.ok !== "boolean") {
      throw new VaultError("nativeUnavailable", "Native messaging host returned invalid payload");
    }

    if (!envelope.ok) {
      const code = mapNativeErrorCode(envelope.error?.code);
      const message = envelope.error?.message || "Native host request failed";
      throw new VaultError(code, message, extraSecrets);
    }

    return envelope.result as TResult;
  }

  async isAvailable(): Promise<boolean> {
    try {
      await this.ping();
      return true;
    } catch (error) {
      if (error instanceof VaultError && error.code === "nativeUnavailable") {
        return false;
      }
      return true;
    }
  }

  ping(): Promise<NativeVaultStatusRaw> {
    return this.call<NativeVaultStatusRaw>("ping", undefined, this.pingTimeoutMs);
  }

  getStatus(): Promise<NativeVaultStatusRaw> {
    return this.call<NativeVaultStatusRaw>("getStatus", undefined, this.timeoutMs);
  }

  unlockWithBiometrics(reason?: string): Promise<NativeVaultStatusRaw> {
    return this.call<NativeVaultStatusRaw>(
      "unlockWithBiometrics",
      reason ? { reason } : {},
      this.interactiveTimeoutMs,
    );
  }

  unlockWithPassword(masterPassword: string): Promise<NativeVaultStatusRaw> {
    return this.call<NativeVaultStatusRaw>(
      "unlockWithPassword",
      { masterPassword },
      this.timeoutMs,
      [masterPassword],
    );
  }

  lock(): Promise<NativeVaultStatusRaw> {
    return this.call<NativeVaultStatusRaw>("lock", undefined, this.timeoutMs);
  }

  sync(): Promise<SyncResult> {
    return this.call<SyncResult>("sync", undefined, this.interactiveTimeoutMs);
  }

  async listItemsForUri(uri: string, matchMode?: UriMatchMode): Promise<VaultItemSummary[]> {
    const params: Record<string, unknown> = { uri };
    if (matchMode !== undefined) {
      params.matchMode = matchMode;
    }
    const res = await this.call<{ items: VaultItemSummary[] }>(
      "listItemsForUri",
      params,
      this.timeoutMs,
    );
    return res.items;
  }

  async searchItems(
    query: string,
    contextUri?: string,
    includeDeleted?: boolean,
  ): Promise<VaultItemSummary[]> {
    const params: Record<string, unknown> = { query };
    if (contextUri !== undefined) {
      params.contextUri = contextUri;
    }
    if (includeDeleted !== undefined) {
      params.includeDeleted = includeDeleted;
    }
    const res = await this.call<{ items: VaultItemSummary[] }>(
      "searchItems",
      params,
      this.timeoutMs,
    );
    return res.items;
  }

  getItem(
    id: string,
    options: { recordUsage?: boolean; includeDeleted?: boolean } = {},
  ): Promise<VaultItem> {
    return this.call<VaultItem>(
      "getItem",
      {
        id,
        recordUsage: options.recordUsage ?? false,
        includeDeleted: options.includeDeleted ?? false,
      },
      this.timeoutMs,
    );
  }

  generateTotp(params: {
    itemId?: string;
    id?: string;
    secret?: string;
    timestampSecs?: number;
  }): Promise<TotpCode> {
    const secrets = params.secret ? [params.secret] : [];
    return this.call<TotpCode>("generateTotp", params, this.timeoutMs, secrets);
  }

  createItem(item: NewVaultItem): Promise<VaultItem> {
    return this.call<VaultItem>(
      "createItem",
      {
        name: item.name,
        cipherType: item.cipherType ?? "login",
        folderId: item.folderId ?? null,
        organizationId: item.organizationId ?? null,
        notes: item.notes ?? null,
        favorite: item.favorite ?? false,
        reprompt: item.reprompt ?? null,
        fields: item.fields ?? [],
        login: item.login ?? null,
        secureNote: item.secureNote ?? null,
        card: item.card ?? null,
        identity: item.identity ?? null,
      },
      this.interactiveTimeoutMs,
      collectNewItemSecrets(item),
    );
  }

  updateItem(item: UpdateVaultItem): Promise<VaultItem> {
    const params: Record<string, unknown> = { id: item.id };
    if (item.name !== undefined) params.name = item.name;
    if (item.folderId !== undefined) params.folderId = item.folderId;
    if (item.notes !== undefined) params.notes = item.notes;
    if (item.favorite !== undefined) params.favorite = item.favorite;
    if (item.reprompt !== undefined) params.reprompt = item.reprompt;
    if (item.fields !== undefined) params.fields = item.fields;
    if (item.login !== undefined) params.login = item.login;
    if (item.secureNote !== undefined) params.secureNote = item.secureNote;
    if (item.card !== undefined) params.card = item.card;
    if (item.identity !== undefined) params.identity = item.identity;

    return this.call<VaultItem>(
      "updateItem",
      params,
      this.interactiveTimeoutMs,
      collectUpdateItemSecrets(item),
    );
  }

  generatePassword(options: PasswordOptions = {}): Promise<{ password: string }> {
    return this.call<{ password: string }>("generatePassword", { ...options }, this.timeoutMs);
  }

  generatePassphrase(options: PassphraseOptions = {}): Promise<{ passphrase: string }> {
    return this.call<{ passphrase: string }>("generatePassphrase", { ...options }, this.timeoutMs);
  }

  async listPasskeysForRp(params: PasskeyListParams): Promise<PasskeySummary[]> {
    const res = await this.call<{ passkeys: PasskeySummary[] }>(
      "passkey_list",
      {
        rpId: params.rpId,
        allowCredentialIds: params.allowCredentialIds,
      },
      this.timeoutMs,
    );
    return res.passkeys;
  }

  createPasskey(params: PasskeyCreateParams): Promise<PasskeyCreateResult> {
    return this.call<PasskeyCreateResult>(
      "passkey_create",
      { ...params },
      this.interactiveTimeoutMs,
    );
  }

  assertPasskey(params: PasskeyAssertParams): Promise<PasskeyAssertResult> {
    return this.call<PasskeyAssertResult>(
      "passkey_assert",
      { ...params },
      this.interactiveTimeoutMs,
    );
  }
}
