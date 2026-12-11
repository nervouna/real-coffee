import { redactSecrets, safeErrorMessage } from "../shared/redact.ts";
import type {
  CipherType,
  FieldType,
  MatchedField,
  NewVaultItem,
  PassphraseOptions,
  PasswordOptions,
  TotpCode,
  UriMatchMode,
  VaultField,
  VaultFido2Credential,
  VaultFolder,
  VaultItem,
  VaultLogin,
  VaultLoginUri,
  VaultPasswordHistory,
  VaultSecureNote,
  WatchtowerReport,
} from "../shared/types.ts";

export type WasmKdfInput =
  | { type: "pbkdf2"; iterations: number }
  | { type: "argon2id"; iterations: number; memoryMb: number; parallelism: number }
  | { kdf: number; kdfIterations: number; kdfMemory?: number | null; kdfParallelism?: number | null };

export interface WasmVaultState {
  userKey: string;
  verifier?: string | null;
}

export interface WasmVaultField {
  name?: string | null;
  fieldType: number | FieldType;
  value?: string | null;
  linkedId?: number | null;
}

export interface WasmVaultLogin {
  username?: string | null;
  password?: string | null;
  totp?: string | null;
  uris?: VaultLoginUri[];
  passwordRevisionDate?: string | null;
  fido2Credentials?: Array<Record<string, unknown>>;
}

export interface WasmVaultItem {
  id: string;
  organizationId?: string | null;
  folderId?: string | null;
  cipherType: number | CipherType;
  name: string;
  notes?: string | null;
  favorite?: boolean;
  reprompt?: number | null;
  fields?: WasmVaultField[];
  login?: WasmVaultLogin | null;
  secureNote?: VaultSecureNote | null;
  card?: Record<string, string | null> | null;
  identity?: Record<string, string | null> | null;
  passwordHistory?: VaultPasswordHistory[];
  collectionIds?: string[];
  revisionDate?: string | null;
  creationDate?: string | null;
  deletedDate?: string | null;
  isApiCredential?: boolean;
  apiCredentialExpiry?: string | null;
}

export interface WasmNewVaultItem {
  organizationId?: string | null;
  folderId?: string | null;
  cipherType: number | CipherType;
  name: string;
  notes?: string | null;
  favorite?: boolean;
  reprompt?: number | null;
  fields?: WasmVaultField[];
  login?: WasmVaultLogin | null;
  secureNote?: VaultSecureNote | null;
  card?: Record<string, string | null> | null;
  identity?: Record<string, string | null> | null;
}

export interface WasmVaultProfile {
  id: string;
  name: string | null;
  email: string;
  emailVerified: boolean | null;
  premium: boolean | null;
  masterPasswordHint: string | null;
  culture: string | null;
  twoFactorEnabled: boolean | null;
  securityStamp: string | null;
  kdf:
    | { type: "pbkdf2"; iterations: number }
    | { type: "argon2id"; iterations: number; memoryMb: number; parallelism: number }
    | null;
}

export interface WasmTotpCode {
  code: string;
  period: number;
  remainingSecs: number;
}

export interface WasmSearchHit {
  item: WasmVaultItem;
  score: number;
  domainMatched: boolean;
  matchedFields: MatchedField[];
}

export interface WasmVaultPasskeyEntry {
  itemId: string;
  itemName: string;
  username?: string | null;
  credentialIndex: number;
  credential: VaultFido2Credential;
  id: string;
  rawId: string;
}

export interface WasmCreatePasskeyResult {
  credential: VaultFido2Credential;
  id: string;
  rawId: string;
  clientDataJson: string;
  authenticatorData: string;
  attestationObject: string;
  publicKeyCose: string;
  publicKeySpki: string;
  algorithm: number;
  transports: string[];
  newItem?: WasmNewVaultItem | null;
  updatedItem?: WasmVaultItem | null;
  cipherRequest?: WireCipherRequest | null;
}

export interface WasmAssertPasskeyResult {
  credential: VaultFido2Credential;
  counterUpdated: boolean;
  id: string;
  rawId: string;
  vaultCredentialId: string;
  clientDataJson: string;
  authenticatorData: string;
  signature: string;
  userHandle?: string | null;
  updatedItem?: WasmVaultItem | null;
  cipherRequest?: WireCipherRequest | null;
}

export interface WasmFrecencyEntry {
  useCount: number;
  lastUsedUnixSecs: number;
}

export type WireCipher = Record<string, unknown> & {
  id: string;
  type: number;
  name: string;
  folderId?: string | null;
  organizationId?: string | null;
  revisionDate?: string | null;
  creationDate?: string | null;
  deletedDate?: string | null;
  login?: (Record<string, unknown> & { passwordRevisionDate?: string | null }) | null;
  passwordHistory?: Array<Record<string, unknown>> | null;
};

export type WireCipherRequest = Record<string, unknown> & {
  type: number;
  name: string;
  folderId?: string | null;
  organizationId?: string | null;
  notes?: string | null;
  favorite: boolean;
  encryptedFor?: string | null;
  login?: (Record<string, unknown> & { passwordRevisionDate?: string | null }) | null;
  passwordHistory?: Array<Record<string, unknown>> | null;
};

export type WireSyncResponse = Record<string, unknown> & {
  object?: string | null;
  profile?: (Record<string, unknown> & {
    id: string;
    email: string;
    key?: string | null;
    privateKey?: string | null;
    kdf?: number | null;
    kdfIterations?: number | null;
    kdfMemory?: number | null;
    kdfParallelism?: number | null;
  }) | null;
  folders?: Array<Record<string, unknown> & { id: string; name: string }> | null;
  collections?: Array<Record<string, unknown>> | null;
  ciphers?: WireCipher[] | null;
};

interface RcWasmExports extends WebAssembly.Exports {
  memory: WebAssembly.Memory;
  rc_wasm_alloc: (len: number) => number;
  rc_wasm_dealloc: (ptr: number, len: number) => void;
  rc_wasm_free_result: (packed: bigint) => void;
  rc_wasm_invoke: (ptr: number, len: number) => bigint;
}

type RpcResponse<T> =
  | { ok: true; result: T }
  | { ok: false; error: { code: string; message: string } };

export interface WasmLoadOptions {
  wasmUrl?: string;
  fetchImpl?: typeof fetch;
  getRandomValues?: (array: Uint8Array<ArrayBuffer>) => Uint8Array<ArrayBuffer>;
}

export class WasmError extends Error {
  readonly code: string;

  constructor(code: string, message: string, extraSecrets: readonly string[] = []) {
    super(redactSecrets(message, extraSecrets));
    this.name = "WasmError";
    this.code = code;
  }
}

const MAX_RANDOM_CHUNK = 65536;

export function cipherTypeFromCode(code: number | CipherType): CipherType {
  if (typeof code === "string") {
    return code;
  }
  switch (code) {
    case 1:
      return "login";
    case 2:
      return "secureNote";
    case 3:
      return "card";
    case 4:
      return "identity";
    case 5:
      return "sshKey";
    default:
      return `other:${code}`;
  }
}

export function cipherTypeToCode(cipherType: CipherType | number): number {
  if (typeof cipherType === "number") {
    return cipherType;
  }
  switch (cipherType) {
    case "login":
      return 1;
    case "secureNote":
      return 2;
    case "card":
      return 3;
    case "identity":
      return 4;
    case "sshKey":
      return 5;
    default: {
      if (cipherType.startsWith("other:")) {
        const parsed = Number(cipherType.slice("other:".length));
        if (Number.isInteger(parsed) && parsed >= 0 && parsed <= 255) {
          return parsed;
        }
      }
      throw new WasmError("invalid_input", `Unsupported cipherType: ${cipherType}`);
    }
  }
}

export function fieldTypeFromCode(code: number | FieldType): FieldType {
  if (typeof code === "string") {
    return code;
  }
  switch (code) {
    case 0:
      return "text";
    case 1:
      return "hidden";
    case 2:
      return "boolean";
    case 3:
      return "linked";
    default:
      return `other:${code}`;
  }
}

export function fieldTypeToCode(fieldType: FieldType | number): number {
  if (typeof fieldType === "number") {
    return fieldType;
  }
  switch (fieldType) {
    case "text":
      return 0;
    case "hidden":
      return 1;
    case "boolean":
      return 2;
    case "linked":
      return 3;
    default: {
      if (fieldType.startsWith("other:")) {
        const parsed = Number(fieldType.slice("other:".length));
        if (Number.isInteger(parsed) && parsed >= 0 && parsed <= 255) {
          return parsed;
        }
      }
      throw new WasmError("invalid_input", `Unsupported fieldType: ${fieldType}`);
    }
  }
}

export function todayUtc(): string {
  return new Date().toISOString().slice(0, 10);
}

export function fromWasmVaultItem(raw: WasmVaultItem): VaultItem {
  const fields: VaultField[] = (raw.fields ?? []).map((field) => ({
    name: field.name ?? null,
    fieldType: fieldTypeFromCode(field.fieldType),
    value: field.value ?? null,
    linkedId: field.linkedId ?? null,
  }));

  const login: VaultLogin | null = raw.login
    ? {
        username: raw.login.username ?? null,
        password: raw.login.password ?? null,
        totp: raw.login.totp ?? null,
        uris: (raw.login.uris ?? []).map((entry) => ({
          uri: entry.uri ?? null,
          matchType: entry.matchType ?? null,
        })),
        passwordRevisionDate: raw.login.passwordRevisionDate ?? null,
        fido2Credentials: (raw.login.fido2Credentials ?? []) as unknown as VaultLogin["fido2Credentials"],
      }
    : null;

  return {
    id: raw.id,
    organizationId: raw.organizationId ?? null,
    folderId: raw.folderId ?? null,
    cipherType: cipherTypeFromCode(raw.cipherType),
    name: raw.name,
    notes: raw.notes ?? null,
    favorite: raw.favorite ?? false,
    reprompt: raw.reprompt ?? null,
    fields,
    login,
    secureNote: raw.secureNote ?? null,
    card: raw.card
      ? {
          cardholderName: raw.card.cardholderName ?? null,
          brand: raw.card.brand ?? null,
          number: raw.card.number ?? null,
          expMonth: raw.card.expMonth ?? null,
          expYear: raw.card.expYear ?? null,
          code: raw.card.code ?? null,
        }
      : null,
    identity: raw.identity
      ? {
          title: raw.identity.title ?? null,
          firstName: raw.identity.firstName ?? null,
          middleName: raw.identity.middleName ?? null,
          lastName: raw.identity.lastName ?? null,
          address1: raw.identity.address1 ?? null,
          address2: raw.identity.address2 ?? null,
          address3: raw.identity.address3 ?? null,
          city: raw.identity.city ?? null,
          state: raw.identity.state ?? null,
          postalCode: raw.identity.postalCode ?? null,
          country: raw.identity.country ?? null,
          company: raw.identity.company ?? null,
          email: raw.identity.email ?? null,
          phone: raw.identity.phone ?? null,
          ssn: raw.identity.ssn ?? null,
          username: raw.identity.username ?? null,
          passportNumber: raw.identity.passportNumber ?? null,
          licenseNumber: raw.identity.licenseNumber ?? null,
        }
      : null,
    passwordHistory: raw.passwordHistory ?? [],
    collectionIds: raw.collectionIds ?? [],
    revisionDate: raw.revisionDate ?? null,
    creationDate: raw.creationDate ?? null,
    deletedDate: raw.deletedDate ?? null,
    isApiCredential: raw.isApiCredential ?? false,
    apiCredentialExpiry: raw.apiCredentialExpiry ?? null,
  };
}

export function toWasmVaultItem(item: VaultItem): WasmVaultItem {
  return {
    id: item.id,
    organizationId: item.organizationId,
    folderId: item.folderId,
    cipherType: cipherTypeToCode(item.cipherType),
    name: item.name,
    notes: item.notes,
    favorite: item.favorite,
    reprompt: item.reprompt,
    fields: item.fields.map((field) => ({
      name: field.name,
      fieldType: fieldTypeToCode(field.fieldType),
      value: field.value,
      linkedId: field.linkedId,
    })),
    login: item.login
      ? {
          username: item.login.username,
          password: item.login.password,
          totp: item.login.totp,
          uris: item.login.uris,
          passwordRevisionDate: item.login.passwordRevisionDate ?? null,
          fido2Credentials: (item.login.fido2Credentials ?? []) as unknown as Array<Record<string, unknown>>,
        }
      : null,
    secureNote: item.secureNote,
    card: item.card ? { ...item.card } : null,
    identity: item.identity ? { ...item.identity } : null,
    passwordHistory: item.passwordHistory ?? [],
    collectionIds: item.collectionIds ?? [],
    revisionDate: item.revisionDate,
    creationDate: item.creationDate,
    deletedDate: item.deletedDate,
  };
}

export function toWasmNewVaultItem(item: NewVaultItem): WasmNewVaultItem {
  const cipherType = cipherTypeToCode(item.cipherType ?? "login");
  const secureNote =
    item.secureNote !== undefined
      ? item.secureNote
      : cipherType === 2
        ? { noteType: 0 }
        : null;

  return {
    organizationId: item.organizationId ?? null,
    folderId: item.folderId ?? null,
    cipherType,
    name: item.name,
    notes: item.notes ?? null,
    favorite: item.favorite ?? false,
    reprompt: item.reprompt ?? null,
    fields: (item.fields ?? []).map((field) => ({
      name: field.name ?? null,
      fieldType: fieldTypeToCode(field.fieldType),
      value: field.value ?? null,
      linkedId: field.linkedId ?? null,
    })),
    login: item.login
      ? {
          username: item.login.username ?? null,
          password: item.login.password ?? null,
          totp: item.login.totp ?? null,
          uris: (item.login.uris ?? []).map((u) => ({
            uri: u.uri ?? null,
            matchType: u.matchType ?? null,
          })),
        }
      : null,
    secureNote,
    card: item.card ? { ...item.card } : null,
    identity: item.identity ? { ...item.identity } : null,
  };
}

export function fromWasmNewVaultItem(raw: WasmNewVaultItem): NewVaultItem {
  return {
    organizationId: raw.organizationId ?? null,
    folderId: raw.folderId ?? null,
    cipherType: cipherTypeFromCode(raw.cipherType),
    name: raw.name,
    notes: raw.notes ?? null,
    favorite: raw.favorite ?? false,
    reprompt: raw.reprompt ?? null,
    fields: (raw.fields ?? []).map((field) => ({
      name: field.name ?? null,
      fieldType: fieldTypeFromCode(field.fieldType),
      value: field.value ?? null,
      linkedId: field.linkedId ?? null,
    })),
    login: raw.login
      ? {
          username: raw.login.username ?? null,
          password: raw.login.password ?? null,
          totp: raw.login.totp ?? null,
          uris: (raw.login.uris ?? []).map((entry) => ({
            uri: entry.uri ?? null,
            matchType: entry.matchType ?? null,
          })),
        }
      : null,
    secureNote: raw.secureNote ?? null,
    card: raw.card ? { ...raw.card } : null,
    identity: raw.identity ? { ...raw.identity } : null,
  };
}

export function fromWasmTotpCode(totp: WasmTotpCode): TotpCode {
  return {
    code: totp.code,
    periodSeconds: totp.period,
    remainingSeconds: totp.remainingSecs,
  };
}

function collectSecretsFromItem(item: WasmVaultItem | WasmNewVaultItem): string[] {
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
    if (field.value) {
      secrets.push(field.value);
    }
  }
  return secrets;
}

function assertValidExports(exportsObj: WebAssembly.Exports): RcWasmExports {
  const candidate = exportsObj as Partial<RcWasmExports>;
  if (
    !(candidate.memory instanceof WebAssembly.Memory) ||
    typeof candidate.rc_wasm_alloc !== "function" ||
    typeof candidate.rc_wasm_dealloc !== "function" ||
    typeof candidate.rc_wasm_free_result !== "function" ||
    typeof candidate.rc_wasm_invoke !== "function"
  ) {
    throw new WasmError("internal", "Invalid rc_wasm exports");
  }
  return candidate as RcWasmExports;
}

function createImports(
  getInstance: () => WebAssembly.Instance | null,
  getRandomValues: (array: Uint8Array<ArrayBuffer>) => Uint8Array<ArrayBuffer>,
): WebAssembly.Imports {
  return {
    env: {
      rc_wasm_get_random(ptr: number, len: number): number {
        const instance = getInstance();
        if (!instance) {
          return -1;
        }
        try {
          const exportsObj = assertValidExports(instance.exports);
          const start = ptr >>> 0;
          const total = len >>> 0;
          for (let offset = 0; offset < total; offset += MAX_RANDOM_CHUNK) {
            const chunk = Math.min(MAX_RANDOM_CHUNK, total - offset);
            const randomBuf = new Uint8Array(new ArrayBuffer(chunk));
            getRandomValues(randomBuf);
            new Uint8Array(exportsObj.memory.buffer, start + offset, chunk).set(randomBuf);
            randomBuf.fill(0);
          }
          return 0;
        } catch {
          return -1;
        }
      },
    },
  };
}

function defaultGetRandomValues(array: Uint8Array<ArrayBuffer>): Uint8Array<ArrayBuffer> {
  return globalThis.crypto.getRandomValues(array);
}

async function instantiateFromUrl(
  url: string,
  options: WasmLoadOptions,
): Promise<RcWasmExports> {
  const fetchFn = options.fetchImpl ?? globalThis.fetch;
  if (typeof fetchFn !== "function") {
    throw new WasmError("internal", "fetch is unavailable to load rc_wasm.wasm");
  }
  const getRandomValues = options.getRandomValues ?? defaultGetRandomValues;
  let currentInstance: WebAssembly.Instance | null = null;
  const imports = createImports(() => currentInstance, getRandomValues);

  const response = await fetchFn(url);
  if (!response.ok) {
    throw new WasmError("network", `Failed to fetch rc_wasm.wasm (HTTP ${response.status})`);
  }

  if (typeof WebAssembly.instantiateStreaming === "function") {
    try {
      const cloned = response.clone();
      const instantiated = await WebAssembly.instantiateStreaming(Promise.resolve(cloned), imports);
      currentInstance = instantiated.instance;
      return assertValidExports(instantiated.instance.exports);
    } catch {
      const fallbackBytes = await response.arrayBuffer();
      const instantiated = await WebAssembly.instantiate(fallbackBytes, imports);
      currentInstance = instantiated.instance;
      return assertValidExports(instantiated.instance.exports);
    }
  }

  const bytes = await response.arrayBuffer();
  const instantiated = await WebAssembly.instantiate(bytes, imports);
  currentInstance = instantiated.instance;
  return assertValidExports(instantiated.instance.exports);
}

async function instantiateFromBytes(
  bytes: ArrayBuffer | Uint8Array,
  getRandomValues: (array: Uint8Array<ArrayBuffer>) => Uint8Array<ArrayBuffer> = defaultGetRandomValues,
): Promise<RcWasmExports> {
  let currentInstance: WebAssembly.Instance | null = null;
  const imports = createImports(() => currentInstance, getRandomValues);
  const bufferCopy =
    bytes instanceof Uint8Array
      ? bytes.slice().buffer
      : bytes.slice(0);
  const instantiated = await WebAssembly.instantiate(bufferCopy, imports);
  currentInstance = instantiated.instance;
  return assertValidExports(instantiated.instance.exports);
}

export class WasmClient {
  private readonly encoder = new TextEncoder();
  private readonly decoder = new TextDecoder();
  private readonly loader: () => Promise<RcWasmExports>;
  private exportsPromise: Promise<RcWasmExports> | null = null;

  private constructor(loader: () => Promise<RcWasmExports>) {
    this.loader = loader;
  }

  static createDefault(options: WasmLoadOptions = {}): WasmClient {
    return new WasmClient(async () => {
      const url =
        options.wasmUrl ??
        (typeof chrome !== "undefined" && typeof chrome.runtime?.getURL === "function"
          ? chrome.runtime.getURL("wasm/rc_wasm.wasm")
          : "");
      if (!url) {
        throw new WasmError("internal", "Unable to resolve rc_wasm.wasm URL");
      }
      return instantiateFromUrl(url, options);
    });
  }

  static async fromUrl(url: string, options: WasmLoadOptions = {}): Promise<WasmClient> {
    const client = new WasmClient(() => instantiateFromUrl(url, options));
    await client.getExports();
    return client;
  }

  static async fromBytes(
    bytes: ArrayBuffer | Uint8Array,
    getRandomValues?: (array: Uint8Array<ArrayBuffer>) => Uint8Array<ArrayBuffer>,
  ): Promise<WasmClient> {
    const client = new WasmClient(() => instantiateFromBytes(bytes, getRandomValues));
    await client.getExports();
    return client;
  }

  private async getExports(): Promise<RcWasmExports> {
    if (!this.exportsPromise) {
      this.exportsPromise = this.loader().catch((err: unknown) => {
        this.exportsPromise = null;
        if (err instanceof WasmError) {
          throw err;
        }
        throw new WasmError("internal", safeErrorMessage(err));
      });
    }
    return this.exportsPromise;
  }

  async invoke<TResult>(
    method: string,
    params: unknown = {},
    extraSecrets: readonly string[] = [],
  ): Promise<TResult> {
    const wasm = await this.getExports();
    const payload = this.encoder.encode(JSON.stringify({ method, params }));
    const ptr = wasm.rc_wasm_alloc(payload.length) >>> 0;
    if (ptr === 0) {
      throw new WasmError("internal", "WASM input allocation failed");
    }

    let packed = 0n;
    try {
      new Uint8Array(wasm.memory.buffer, ptr, payload.length).set(payload);
      packed = wasm.rc_wasm_invoke(ptr, payload.length);
      const outPtr = Number((packed >> 32n) & 0xffffffffn);
      const outLen = Number(packed & 0xffffffffn);
      if (outPtr === 0 || outLen === 0) {
        throw new WasmError("internal", "WASM invocation returned empty output");
      }
      const rawJson = this.decoder.decode(new Uint8Array(wasm.memory.buffer, outPtr, outLen));
      const parsed = JSON.parse(rawJson) as RpcResponse<TResult>;
      if (!parsed.ok) {
        throw new WasmError(parsed.error.code, parsed.error.message, extraSecrets);
      }
      return parsed.result;
    } catch (error) {
      if (error instanceof WasmError) {
        throw error;
      }
      throw new WasmError("internal", safeErrorMessage(error, extraSecrets), extraSecrets);
    } finally {
      payload.fill(0);
      if (packed !== 0n) {
        wasm.rc_wasm_free_result(packed);
      }
      wasm.rc_wasm_dealloc(ptr, payload.length);
    }
  }

  version(): Promise<{ version: string }> {
    return this.invoke("version", {});
  }

  deriveLoginProof(params: {
    email: string;
    masterPassword: string;
    kdf: WasmKdfInput;
  }): Promise<{ masterPasswordHash: string; stretchedKey: string }> {
    return this.invoke("deriveLoginProof", params, [params.masterPassword]);
  }

  unlockWithKeys(params: {
    stretchedKey?: string;
    protectedKey?: string;
    userKey?: string;
    verifier?: string;
    wrappingKey?: string;
  }): Promise<{
    userKey: string;
    verifier: string;
    wrappedUserKey?: string;
    state: WasmVaultState;
  }> {
    const secrets = [params.stretchedKey, params.userKey, params.wrappingKey].filter(
      (v): v is string => typeof v === "string" && v.length > 0,
    );
    return this.invoke("unlockWithKeys", params, secrets);
  }

  decryptSyncPayload(params: {
    userKey?: string;
    state?: WasmVaultState | string;
    sync: WireSyncResponse | string;
  }): Promise<{
    items: WasmVaultItem[];
    folders: VaultFolder[];
    profile: WasmVaultProfile | null;
  }> {
    const secrets = [
      params.userKey,
      typeof params.state === "string" ? params.state : params.state?.userKey,
    ].filter((v): v is string => typeof v === "string" && v.length > 0);
    return this.invoke("decryptSyncPayload", params, secrets);
  }

  encryptNewItem(params: {
    userKey?: string;
    state?: WasmVaultState | string;
    item: WasmNewVaultItem;
  }): Promise<{ cipherRequest: WireCipherRequest }> {
    const secrets = [
      params.userKey,
      typeof params.state === "string" ? params.state : params.state?.userKey,
      ...collectSecretsFromItem(params.item),
    ].filter((v): v is string => typeof v === "string" && v.length > 0);
    return this.invoke("encryptNewItem", params, secrets);
  }

  encryptUpdateItem(params: {
    userKey?: string;
    state?: WasmVaultState | string;
    existingCipher: WireCipher;
    item: WasmVaultItem;
    nowIso8601?: string;
    nowUnixSecs?: number;
  }): Promise<{ cipherRequest: WireCipherRequest }> {
    const secrets = [
      params.userKey,
      typeof params.state === "string" ? params.state : params.state?.userKey,
      ...collectSecretsFromItem(params.item),
    ].filter((v): v is string => typeof v === "string" && v.length > 0);
    return this.invoke("encryptUpdateItem", params, secrets);
  }

  matchingItems(params: {
    targetUri: string;
    items: WasmVaultItem[];
    defaultUriMatchMode?: UriMatchMode;
  }): Promise<{ items: WasmVaultItem[] }> {
    return this.invoke("matchingItems", params);
  }

  searchItems(params: {
    items: WasmVaultItem[];
    query?: string;
    contextUri?: string;
    folders?: VaultFolder[];
    frecency?: Record<string, WasmFrecencyEntry>;
    nowUnixSecs?: number;
    defaultUriMatchMode?: UriMatchMode;
    includeDeleted?: boolean;
  }): Promise<{ hits: WasmSearchHit[] }> {
    return this.invoke("searchItems", params);
  }

  generateTotp(params: { rawSecret: string; timestampSecs: number }): Promise<WasmTotpCode> {
    return this.invoke("generateTotp", params, [params.rawSecret]);
  }

  generatePassword(params: PasswordOptions = {}): Promise<{ password: string }> {
    return this.invoke("generatePassword", params);
  }

  generatePassphrase(params: PassphraseOptions = {}): Promise<{ passphrase: string }> {
    return this.invoke("generatePassphrase", params);
  }

  analyzeVault(params: {
    items: WasmVaultItem[];
    today?: string;
  }): Promise<{ report: WatchtowerReport }> {
    return this.invoke("analyzeVault", { ...params, today: params.today ?? todayUtc() });
  }

  newApiCredential(params: {
    name: string;
    login: WasmVaultLogin;
    expiry?: string | null;
    extraFields?: WasmVaultField[];
  }): Promise<{ item: WasmNewVaultItem }> {
    const secrets = [params.login.password, params.login.totp].filter(
      (v): v is string => typeof v === "string" && v.length > 0,
    );
    return this.invoke("newApiCredential", params, secrets);
  }

  listPasskeysForRp(params: {
    items: WasmVaultItem[];
    rpId: string;
    allowCredentials?: string[];
  }): Promise<{ passkeys: WasmVaultPasskeyEntry[] }> {
    return this.invoke("listPasskeysForRp", params);
  }

  createPasskey(params: {
    rpId: string;
    rpName?: string | null;
    userHandle: string;
    userName: string;
    userDisplayName?: string | null;
    challenge?: string | null;
    origin?: string | null;
    crossOrigin?: boolean;
    clientDataJson?: string | null;
    clientDataHash?: string | null;
    pubKeyCredParams?: number[];
    discoverable?: boolean;
    userVerified?: boolean;
    nowIso8601?: string;
    nowUnixSecs?: number;
    items?: WasmVaultItem[];
    excludeCredentials?: string[];
    itemName?: string | null;
    targetItem?: WasmVaultItem;
    existingCipher?: WireCipher;
    userKey?: string;
    state?: WasmVaultState | string;
  }): Promise<WasmCreatePasskeyResult> {
    const secrets = [
      params.userKey,
      typeof params.state === "string" ? params.state : params.state?.userKey,
      ...(params.targetItem ? collectSecretsFromItem(params.targetItem) : []),
    ].filter((v): v is string => typeof v === "string" && v.length > 0);
    return this.invoke("createPasskey", params, secrets);
  }

  assertPasskey(params: {
    credential?: VaultFido2Credential;
    items?: WasmVaultItem[];
    itemId?: string | null;
    credentialId?: string | null;
    rpId: string;
    challenge?: string | null;
    origin?: string | null;
    crossOrigin?: boolean;
    clientDataJson?: string | null;
    clientDataHash?: string | null;
    userVerified?: boolean;
    existingCipher?: WireCipher;
    userKey?: string;
    state?: WasmVaultState | string;
    nowIso8601?: string;
    nowUnixSecs?: number;
  }): Promise<WasmAssertPasskeyResult> {
    const secrets = [
      params.userKey,
      typeof params.state === "string" ? params.state : params.state?.userKey,
      params.credential?.keyValue ?? undefined,
    ].filter((v): v is string => typeof v === "string" && v.length > 0);
    return this.invoke("assertPasskey", params, secrets);
  }

  verifyPasskeySignature(params: {
    publicKeyCose: string;
    authenticatorData: string;
    clientDataJson: string;
    signature: string;
  }): Promise<{ valid: boolean }> {
    return this.invoke("verifyPasskeySignature", params);
  }
}
