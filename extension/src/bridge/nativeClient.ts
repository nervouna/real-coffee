import { safeErrorMessage } from "../shared/redact.ts";
import {
  VaultError,
  isRepromptSummary,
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
  type ReleasedVaultItem,
  type SyncResult,
  type TotpCode,
  type UpdateVaultItem,
  type UriMatchMode,
  type VaultErrorCode,
  type VaultItemSummary,
  type VaultStatus,
} from "../shared/types.ts";

export const NATIVE_HOST_NAME = "io.damao.realcoffee";

const DEFAULT_TIMEOUT_MS = 5000;
const PING_TIMEOUT_MS = 1500;
const INTERACTIVE_TIMEOUT_MS = 60000;
const HOST_DISCONNECTED_MESSAGE = "Native messaging host disconnected";

export interface NativePortLike {
  postMessage(message: unknown): void;
  disconnect(): void;
  readonly onMessage: { addListener(listener: (message: unknown) => void): void };
  readonly onDisconnect: { addListener(listener: () => void): void };
}

export type ConnectNativeFn = (application: string) => NativePortLike;

export type NativeHostEvent = "locked" | "disconnected";

export type NativeHostEventListener = (event: NativeHostEvent) => void;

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
  connectNative?: ConnectNativeFn;
  lastError?: () => string | undefined;
}

interface PendingNativeRequest {
  port: NativePortLike;
  resolve: (response: unknown) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

const KNOWN_NATIVE_ERROR_CODES = new Set<VaultErrorCode>([
  "notSignedIn",
  "locked",
  "biometricsCancelled",
  "biometricsUnavailable",
  "authFailed",
  "invalidRequest",
  "repromptRequired",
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

function defaultConnectNative(): ConnectNativeFn | null {
  if (
    typeof chrome !== "undefined" &&
    chrome.runtime &&
    typeof chrome.runtime.connectNative === "function"
  ) {
    return (application) => chrome.runtime.connectNative(application);
  }
  return null;
}

function defaultLastError(): string | undefined {
  if (typeof chrome === "undefined") {
    return undefined;
  }
  return chrome.runtime?.lastError?.message;
}

function isStatusLockedPush(frame: { type?: unknown; status?: unknown }): boolean {
  return frame.type === "status" && frame.status === "locked";
}

export class NativeConnection {
  readonly timeoutMs: number;
  readonly pingTimeoutMs: number;
  readonly interactiveTimeoutMs: number;
  private readonly hostName: string;
  private readonly connectNative: ConnectNativeFn | null;
  private readonly lastError: () => string | undefined;
  private readonly pending = new Map<string, PendingNativeRequest>();
  private readonly listeners = new Set<NativeHostEventListener>();
  private port: NativePortLike | null = null;
  private nextId = 1;

  constructor(options: NativeClientOptions = {}) {
    this.hostName = options.hostName ?? NATIVE_HOST_NAME;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.pingTimeoutMs = options.pingTimeoutMs ?? Math.min(this.timeoutMs, PING_TIMEOUT_MS);
    this.interactiveTimeoutMs = options.interactiveTimeoutMs ?? INTERACTIVE_TIMEOUT_MS;
    this.connectNative = options.connectNative ?? defaultConnectNative();
    this.lastError = options.lastError ?? defaultLastError;
  }

  isConnected(): boolean {
    return this.port !== null;
  }

  onHostEvent(listener: NativeHostEventListener): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  request(payload: Record<string, unknown>, timeoutMs: number): Promise<unknown> {
    const port = this.ensurePort();
    const id = `rc-${this.nextId++}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.delete(id)) {
          reject(new Error(`Native messaging request timed out after ${timeoutMs}ms`));
        }
      }, timeoutMs);
      this.pending.set(id, { port, resolve, reject, timer });
      try {
        port.postMessage({ id, ...payload });
      } catch (error) {
        this.closed(port, error instanceof Error ? error.message : HOST_DISCONNECTED_MESSAGE);
      }
    });
  }

  releaseIfIdle(): void {
    const port = this.port;
    if (!port) {
      return;
    }
    for (const entry of this.pending.values()) {
      if (entry.port === port) {
        return;
      }
    }
    this.port = null;
    port.disconnect();
  }

  private ensurePort(): NativePortLike {
    if (this.port) {
      return this.port;
    }
    if (!this.connectNative) {
      throw new VaultError("nativeUnavailable", "Chrome nativeMessaging API is unavailable");
    }
    const port = this.connectNative(this.hostName);
    this.port = port;
    port.onMessage.addListener((message) => {
      this.received(port, message);
    });
    port.onDisconnect.addListener(() => {
      this.closed(port, this.lastError() ?? HOST_DISCONNECTED_MESSAGE);
    });
    return port;
  }

  private received(port: NativePortLike, message: unknown): void {
    if (port !== this.port || !message || typeof message !== "object") {
      return;
    }
    const frame = message as { id?: unknown; type?: unknown; status?: unknown };
    if (frame.id === undefined || frame.id === null) {
      if (isStatusLockedPush(frame)) {
        this.emit("locked");
      }
      return;
    }
    if (typeof frame.id !== "string") {
      return;
    }
    const entry = this.pending.get(frame.id);
    if (!entry || entry.port !== port) {
      return;
    }
    this.pending.delete(frame.id);
    clearTimeout(entry.timer);
    entry.resolve(message);
  }

  private closed(port: NativePortLike, reason: string): void {
    if (port !== this.port) {
      return;
    }
    this.port = null;
    for (const [id, entry] of this.pending) {
      if (entry.port === port) {
        this.pending.delete(id);
        clearTimeout(entry.timer);
        entry.reject(new Error(reason));
      }
    }
    this.emit("disconnected");
  }

  private emit(event: NativeHostEvent): void {
    for (const listener of [...this.listeners]) {
      listener(event);
    }
  }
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

function toReleasedItem(raw: ReleasedVaultItem): ReleasedVaultItem {
  if (!isRepromptSummary(raw)) {
    return raw;
  }
  return {
    id: raw.id,
    name: raw.name,
    cipherType: raw.cipherType,
    folderId: raw.folderId ?? null,
    favorite: raw.favorite === true,
    reprompt: raw.reprompt ?? null,
    username: raw.username ?? null,
    uris: (raw.uris ?? []).map((entry) => ({
      uri: entry.uri ?? null,
      matchType: entry.matchType ?? null,
    })),
    hasTotp: raw.hasTotp === true,
    requiresReprompt: true,
  };
}

export type PasskeyReprompt = { biometric: true } | { masterPassword: string };

function passkeyPayload(
  params: PasskeyCreateParams | PasskeyAssertParams,
  reprompt: PasskeyReprompt | undefined,
): { payload: Record<string, unknown>; secrets: string[] } {
  const payload: Record<string, unknown> = { ...params };
  delete payload.userVerified;
  delete payload.biometricReprompt;
  delete payload.includeReprompt;
  delete payload.masterPassword;
  if (reprompt === undefined) {
    return { payload, secrets: [] };
  }
  if ("masterPassword" in reprompt) {
    payload.masterPassword = reprompt.masterPassword;
    return { payload, secrets: [reprompt.masterPassword] };
  }
  payload.biometricReprompt = true;
  return { payload, secrets: [] };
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
  private readonly connection: NativeConnection;
  private readonly userActivity: boolean;
  private readonly timeoutMs: number;
  private readonly pingTimeoutMs: number;
  private readonly interactiveTimeoutMs: number;

  constructor(options: NativeClientOptions | NativeConnection = {}, userActivity = false) {
    this.connection = options instanceof NativeConnection ? options : new NativeConnection(options);
    this.userActivity = userActivity;
    this.timeoutMs = this.connection.timeoutMs;
    this.pingTimeoutMs = this.connection.pingTimeoutMs;
    this.interactiveTimeoutMs = this.connection.interactiveTimeoutMs;
  }

  withUserActivity(): NativeClient {
    return new NativeClient(this.connection, true);
  }

  isConnected(): boolean {
    return this.connection.isConnected();
  }

  onHostEvent(listener: NativeHostEventListener): () => void {
    return this.connection.onHostEvent(listener);
  }

  private async call<TResult>(
    method: string,
    params: Record<string, unknown> | undefined,
    timeoutMs: number,
    extraSecrets: readonly string[] = [],
  ): Promise<TResult> {
    const payload: Record<string, unknown> = params === undefined ? { method } : { method, params };
    if (this.userActivity) {
      payload.userActivity = true;
    }

    let rawResponse: unknown;
    try {
      rawResponse = await this.connection.request(payload, timeoutMs);
    } catch (error) {
      if (error instanceof VaultError) {
        throw error;
      }
      const message = safeErrorMessage(error, extraSecrets);
      if (isHostUnavailableError(message)) {
        throw new VaultError("nativeUnavailable", message, extraSecrets);
      }
      throw new VaultError("nativeUnavailable", `Native host error: ${message}`, extraSecrets);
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

  async isAvailable(options: { keepConnection?: boolean } = {}): Promise<boolean> {
    try {
      await this.ping();
      return true;
    } catch (error) {
      if (error instanceof VaultError && error.code === "nativeUnavailable") {
        return false;
      }
      return true;
    } finally {
      if (options.keepConnection === false) {
        this.connection.releaseIfIdle();
      }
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

  async getItem(
    id: string,
    options: { recordUsage?: boolean; includeDeleted?: boolean } = {},
  ): Promise<ReleasedVaultItem> {
    const item = await this.call<ReleasedVaultItem>(
      "getItem",
      {
        id,
        recordUsage: options.recordUsage ?? false,
        includeDeleted: options.includeDeleted ?? false,
      },
      this.timeoutMs,
    );
    return toReleasedItem(item);
  }

  async getItemWithMasterPassword(
    id: string,
    masterPassword: string,
    options: { recordUsage?: boolean; includeDeleted?: boolean } = {},
  ): Promise<ReleasedVaultItem> {
    const item = await this.call<ReleasedVaultItem>(
      "getItemWithMasterPassword",
      {
        id,
        masterPassword,
        recordUsage: options.recordUsage ?? false,
        includeDeleted: options.includeDeleted ?? false,
      },
      this.interactiveTimeoutMs,
      [masterPassword],
    );
    return toReleasedItem(item);
  }

  verifyMasterPassword(masterPassword: string): Promise<{ verified: true }> {
    return this.call<{ verified: true }>(
      "verifyMasterPassword",
      { masterPassword },
      this.interactiveTimeoutMs,
      [masterPassword],
    );
  }

  generateTotp(params: {
    itemId?: string;
    id?: string;
    secret?: string;
    timestampSecs?: number;
    masterPassword?: string;
  }): Promise<TotpCode> {
    const secrets = [params.secret, params.masterPassword].filter(
      (value): value is string => typeof value === "string" && value.length > 0,
    );
    const timeoutMs =
      params.masterPassword === undefined ? this.timeoutMs : this.interactiveTimeoutMs;
    return this.call<TotpCode>("generateTotp", params, timeoutMs, secrets);
  }

  async createItem(item: NewVaultItem): Promise<ReleasedVaultItem> {
    const created = await this.call<ReleasedVaultItem>(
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
    return toReleasedItem(created);
  }

  async updateItem(item: UpdateVaultItem, masterPassword?: string): Promise<ReleasedVaultItem> {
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
    const secrets = collectUpdateItemSecrets(item);
    if (masterPassword !== undefined) {
      params.masterPassword = masterPassword;
      secrets.push(masterPassword);
    }

    const updated = await this.call<ReleasedVaultItem>(
      "updateItem",
      params,
      this.interactiveTimeoutMs,
      secrets,
    );
    return toReleasedItem(updated);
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
        includeReprompt: true,
      },
      this.timeoutMs,
    );
    return res.passkeys;
  }

  createPasskey(params: PasskeyCreateParams, reprompt?: PasskeyReprompt): Promise<PasskeyCreateResult> {
    const { payload, secrets } = passkeyPayload(params, reprompt);
    return this.call<PasskeyCreateResult>("passkey_create", payload, this.interactiveTimeoutMs, secrets);
  }

  assertPasskey(params: PasskeyAssertParams, reprompt?: PasskeyReprompt): Promise<PasskeyAssertResult> {
    const { payload, secrets } = passkeyPayload(params, reprompt);
    return this.call<PasskeyAssertResult>("passkey_assert", payload, this.interactiveTimeoutMs, secrets);
  }
}
