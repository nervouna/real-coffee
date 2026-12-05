import {
  DEFAULT_SETTINGS,
  VaultError,
  type ExtensionSettings,
  type UriMatchMode,
  type VaultTransportPreference,
} from "../shared/types.ts";

export interface StorageAreaLike {
  get<T = Record<string, unknown>>(
    keys?: string | string[] | Record<string, unknown> | null,
  ): Promise<T>;
  set(items: Record<string, unknown>): Promise<void>;
  remove(keys: string | string[]): Promise<void>;
  clear?(): Promise<void>;
}

export interface EncryptedBlob {
  saltB64: string;
  ivB64: string;
  ctB64: string;
}

export interface SessionAreaLike extends StorageAreaLike {
  setAccessLevel?: (options: { accessLevel: string }) => Promise<void> | void;
}

const TOKEN_KEY_INFO = new TextEncoder().encode("io.damao.realcoffee/token-encryption/v1");
const TOKEN_KEY_SALT_BYTES = 16;

const SETTINGS_STORAGE_KEY = "rc.settings.v1";

const VALID_TRANSPORTS = new Set<VaultTransportPreference>(["auto", "native", "wasm"]);
const VALID_MATCH_MODES = new Set<UriMatchMode>([
  "baseDomain",
  "host",
  "startsWith",
  "exact",
  "regularExpression",
  "never",
]);

class FallbackMemoryStorageArea implements StorageAreaLike {
  private readonly store = new Map<string, unknown>();

  async get<T = Record<string, unknown>>(
    keys?: string | string[] | Record<string, unknown> | null,
  ): Promise<T> {
    if (keys === null || keys === undefined) {
      return Object.fromEntries(this.store.entries()) as T;
    }
    if (typeof keys === "string") {
      const out: Record<string, unknown> = {};
      if (this.store.has(keys)) {
        out[keys] = structuredClone(this.store.get(keys));
      }
      return out as T;
    }
    if (Array.isArray(keys)) {
      const out: Record<string, unknown> = {};
      for (const key of keys) {
        if (this.store.has(key)) {
          out[key] = structuredClone(this.store.get(key));
        }
      }
      return out as T;
    }
    const out: Record<string, unknown> = {};
    for (const [key, fallback] of Object.entries(keys)) {
      out[key] = this.store.has(key)
        ? structuredClone(this.store.get(key))
        : structuredClone(fallback);
    }
    return out as T;
  }

  async set(items: Record<string, unknown>): Promise<void> {
    for (const [key, value] of Object.entries(items)) {
      if (value === undefined) {
        this.store.delete(key);
      } else {
        this.store.set(key, structuredClone(value));
      }
    }
  }

  async remove(keys: string | string[]): Promise<void> {
    const list = Array.isArray(keys) ? keys : [keys];
    for (const key of list) {
      this.store.delete(key);
    }
  }

  async clear(): Promise<void> {
    this.store.clear();
  }
}

export function createDefaultLocalStorage(): StorageAreaLike {
  if (typeof chrome !== "undefined" && chrome.storage?.local) {
    return chrome.storage.local as unknown as StorageAreaLike;
  }
  return new FallbackMemoryStorageArea();
}

export class TrustedSessionStorageArea implements StorageAreaLike {
  private readonly area: SessionAreaLike;
  private restricted: Promise<void> | null = null;

  constructor(area: SessionAreaLike) {
    this.area = area;
  }

  private restrict(): Promise<void> {
    if (!this.restricted) {
      const pending = (async () => {
        if (typeof this.area.setAccessLevel !== "function") {
          throw new VaultError(
            "internalError",
            "Session storage cannot be restricted to trusted contexts",
          );
        }
        await this.area.setAccessLevel({ accessLevel: "TRUSTED_CONTEXTS" });
      })();
      pending.catch(() => {
        if (this.restricted === pending) {
          this.restricted = null;
        }
      });
      this.restricted = pending;
    }
    return this.restricted;
  }

  async get<T = Record<string, unknown>>(
    keys?: string | string[] | Record<string, unknown> | null,
  ): Promise<T> {
    await this.restrict();
    return this.area.get<T>(keys);
  }

  async set(items: Record<string, unknown>): Promise<void> {
    await this.restrict();
    await this.area.set(items);
  }

  async remove(keys: string | string[]): Promise<void> {
    await this.area.remove(keys);
  }

  async clear(): Promise<void> {
    await this.area.clear?.();
  }
}

export function createDefaultSessionStorage(): StorageAreaLike {
  if (typeof chrome !== "undefined" && chrome.storage?.session) {
    return new TrustedSessionStorageArea(chrome.storage.session as unknown as SessionAreaLike);
  }
  return new FallbackMemoryStorageArea();
}

export function normalizeSettings(
  raw: Partial<ExtensionSettings> | undefined,
  base: ExtensionSettings = DEFAULT_SETTINGS,
): ExtensionSettings {
  const input = raw ?? {};
  const transportPreference =
    input.transportPreference && VALID_TRANSPORTS.has(input.transportPreference)
      ? input.transportPreference
      : base.transportPreference;
  const defaultUriMatchMode =
    input.defaultUriMatchMode && VALID_MATCH_MODES.has(input.defaultUriMatchMode)
      ? input.defaultUriMatchMode
      : base.defaultUriMatchMode;

  const lockTimeoutMinutes =
    typeof input.lockTimeoutMinutes === "number" &&
    Number.isFinite(input.lockTimeoutMinutes) &&
    input.lockTimeoutMinutes >= 0
      ? Math.floor(input.lockTimeoutMinutes)
      : base.lockTimeoutMinutes;

  const clipboardClearSeconds =
    typeof input.clipboardClearSeconds === "number" &&
    Number.isFinite(input.clipboardClearSeconds) &&
    input.clipboardClearSeconds >= 0
      ? Math.floor(input.clipboardClearSeconds)
      : base.clipboardClearSeconds;

  const serverUrl =
    typeof input.serverUrl === "string" ? input.serverUrl.trim() : base.serverUrl;

  return {
    transportPreference,
    serverUrl,
    lockTimeoutMinutes,
    clipboardClearSeconds,
    defaultUriMatchMode,
    autofillOnPageLoad:
      typeof input.autofillOnPageLoad === "boolean"
        ? input.autofillOnPageLoad
        : base.autofillOnPageLoad,
    showInlineMenu:
      typeof input.showInlineMenu === "boolean" ? input.showInlineMenu : base.showInlineMenu,
    askToSaveLogins:
      typeof input.askToSaveLogins === "boolean" ? input.askToSaveLogins : base.askToSaveLogins,
  };
}

export class SettingsStore {
  private readonly storage: StorageAreaLike;

  constructor(storage: StorageAreaLike = createDefaultLocalStorage()) {
    this.storage = storage;
  }

  async load(): Promise<ExtensionSettings> {
    const result = await this.storage.get<Record<string, unknown>>(SETTINGS_STORAGE_KEY);
    const saved = result[SETTINGS_STORAGE_KEY] as Partial<ExtensionSettings> | undefined;
    return normalizeSettings(saved);
  }

  async save(patch: Partial<ExtensionSettings>): Promise<ExtensionSettings> {
    const current = await this.load();
    const merged = normalizeSettings(patch, current);
    await this.storage.set({ [SETTINGS_STORAGE_KEY]: merged });
    return merged;
  }
}

export function bytesToBase64(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i]!);
  }
  return btoa(binary);
}

export function base64ToBytes(encoded: string): Uint8Array<ArrayBuffer> {
  const binary = atob(encoded);
  const out = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    out[i] = binary.charCodeAt(i);
  }
  return out;
}

async function deriveTokenKey(
  userKeyB64: string,
  salt: Uint8Array<ArrayBuffer>,
  usages: KeyUsage[],
): Promise<CryptoKey> {
  const raw = base64ToBytes(userKeyB64);
  if (raw.length < 32) {
    raw.fill(0);
    throw new VaultError("internalError", "Invalid user key length for token encryption");
  }
  try {
    const material = await globalThis.crypto.subtle.importKey("raw", raw, "HKDF", false, [
      "deriveKey",
    ]);
    return await globalThis.crypto.subtle.deriveKey(
      { name: "HKDF", hash: "SHA-256", salt, info: TOKEN_KEY_INFO },
      material,
      { name: "AES-GCM", length: 256 },
      false,
      usages,
    );
  } finally {
    raw.fill(0);
  }
}

export async function encryptJsonWithUserKey(
  userKeyB64: string,
  payload: unknown,
): Promise<EncryptedBlob> {
  const salt = new Uint8Array(TOKEN_KEY_SALT_BYTES);
  globalThis.crypto.getRandomValues(salt);
  const cryptoKey = await deriveTokenKey(userKeyB64, salt, ["encrypt"]);
  const iv = new Uint8Array(12);
  globalThis.crypto.getRandomValues(iv);
  const encoded = new TextEncoder().encode(JSON.stringify(payload));
  try {
    const ciphertext = await globalThis.crypto.subtle.encrypt(
      { name: "AES-GCM", iv },
      cryptoKey,
      encoded,
    );
    return {
      saltB64: bytesToBase64(salt),
      ivB64: bytesToBase64(iv),
      ctB64: bytesToBase64(new Uint8Array(ciphertext)),
    };
  } finally {
    encoded.fill(0);
  }
}

export async function decryptJsonWithUserKey<T>(
  userKeyB64: string,
  blob: EncryptedBlob,
): Promise<T> {
  if (typeof blob.saltB64 !== "string" || blob.saltB64.length === 0) {
    throw new VaultError("authFailed", "Unsupported token blob format");
  }
  const cryptoKey = await deriveTokenKey(userKeyB64, base64ToBytes(blob.saltB64), ["decrypt"]);
  const ivBytes = base64ToBytes(blob.ivB64);
  const iv = new Uint8Array(ivBytes.length);
  iv.set(ivBytes);
  const ctBytes = base64ToBytes(blob.ctB64);
  const ciphertext = new Uint8Array(ctBytes.length);
  ciphertext.set(ctBytes);
  const plaintext = await globalThis.crypto.subtle.decrypt(
    { name: "AES-GCM", iv },
    cryptoKey,
    ciphertext,
  );
  const decoded = new TextDecoder().decode(new Uint8Array(plaintext));
  return JSON.parse(decoded) as T;
}

export async function decryptLegacyTokenBlobForMigration<T>(
  userKeyB64: string,
  blob: { ivB64: string; ctB64: string },
): Promise<T> {
  const raw = base64ToBytes(userKeyB64);
  if (raw.length < 32) {
    raw.fill(0);
    throw new VaultError("internalError", "Invalid user key length for token encryption");
  }
  const keySlice = raw.slice(0, 32);
  raw.fill(0);
  let cryptoKey: CryptoKey;
  try {
    cryptoKey = await globalThis.crypto.subtle.importKey(
      "raw",
      keySlice,
      { name: "AES-GCM" },
      false,
      ["decrypt"],
    );
  } finally {
    keySlice.fill(0);
  }
  const plaintext = await globalThis.crypto.subtle.decrypt(
    { name: "AES-GCM", iv: base64ToBytes(blob.ivB64) },
    cryptoKey,
    base64ToBytes(blob.ctB64),
  );
  return JSON.parse(new TextDecoder().decode(new Uint8Array(plaintext))) as T;
}
