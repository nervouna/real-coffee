import { safeErrorMessage } from "../shared/redact.ts";
import {
  VaultError,
  type KdfConfig,
  type TwoFactorChallenge,
} from "../shared/types.ts";
import type { WireCipher, WireCipherRequest, WireSyncResponse } from "../wasm/client.ts";

const DEFAULT_HTTP_TIMEOUT_MS = 30000;
const CHROME_EXTENSION_DEVICE_TYPE = "2";

export interface HttpAuthSession {
  accessToken: string;
  tokenType: string;
  expiresIn: number;
  refreshToken: string | null;
  encryptedUserKey: string | null;
  privateKey: string | null;
  twoFactorToken: string | null;
  kdf: KdfConfig | null;
}

export type HttpLoginOutcome =
  | { kind: "authenticated"; session: HttpAuthSession }
  | { kind: "twoFactorRequired"; challenge: TwoFactorChallenge };

export interface HttpLoginParams {
  email: string;
  masterPasswordHash: string;
  deviceIdentifier: string;
  deviceName: string;
  twoFactor?: {
    provider: number;
    token: string;
    remember?: boolean;
  };
}

export interface HttpClientOptions {
  fetchImpl?: typeof fetch;
  timeoutMs?: number;
  clientId?: string;
}

function isLoopbackHostname(hostname: string): boolean {
  const lower = hostname.toLowerCase();
  return lower === "localhost" || lower === "127.0.0.1" || lower === "[::1]" || lower === "::1";
}

export function normalizeServerUrl(raw: string): URL {
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new VaultError("invalidRequest", "Server URL cannot be empty");
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new VaultError("invalidRequest", "Invalid server URL");
  }

  if (!parsed.hostname) {
    throw new VaultError("invalidRequest", "Server URL must include a valid host");
  }
  if (parsed.username || parsed.password) {
    throw new VaultError("invalidRequest", "Server URL must not contain embedded credentials");
  }
  if (parsed.search || parsed.hash) {
    throw new VaultError("invalidRequest", "Server URL must not contain a query or fragment");
  }

  if (parsed.protocol === "https:") {
    return parsed;
  }
  if (parsed.protocol === "http:") {
    if (isLoopbackHostname(parsed.hostname)) {
      return parsed;
    }
    throw new VaultError(
      "invalidRequest",
      "HTTP server URL is only permitted for loopback hosts (127.0.0.1, localhost, [::1])",
    );
  }

  throw new VaultError("invalidRequest", `Unsupported server URL scheme: ${parsed.protocol}`);
}

export function buildEndpointUrl(baseUrl: URL, segments: readonly string[]): string {
  const url = new URL(baseUrl.toString());
  const basePath = url.pathname.replace(/\/+$/, "");
  const encodedSegments = segments.map((segment) => encodeURIComponent(segment));
  url.pathname = `${basePath}/${encodedSegments.join("/")}`;
  return url.toString();
}

export function normalizeEmail(email: string): string {
  return email.trim().toLowerCase();
}

function parseKdfFromWire(wire: Record<string, unknown>): KdfConfig | null {
  const kdfType = wire.kdf ?? wire.Kdf;
  const iterations = wire.kdfIterations ?? wire.KdfIterations;
  const memoryMb = wire.kdfMemory ?? wire.KdfMemory;
  const parallelism = wire.kdfParallelism ?? wire.KdfParallelism;

  if (typeof kdfType !== "number" || typeof iterations !== "number") {
    return null;
  }
  if (kdfType === 0) {
    if (!Number.isInteger(iterations) || iterations <= 0) {
      throw new VaultError("invalidRequest", "PBKDF2 iterations must be at least 1");
    }
    return { type: "pbkdf2", iterations };
  }
  if (kdfType === 1) {
    if (
      typeof memoryMb !== "number" ||
      typeof parallelism !== "number" ||
      iterations <= 0 ||
      memoryMb <= 0 ||
      parallelism <= 0
    ) {
      throw new VaultError("invalidRequest", "Invalid Argon2id KDF parameters");
    }
    return { type: "argon2id", iterations, memoryMb, parallelism };
  }
  throw new VaultError("invalidRequest", `Unsupported KDF type: ${String(kdfType)}`);
}

function nonEmptyString(value: unknown): string | null {
  if (typeof value !== "string") {
    return null;
  }
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function extractErrorMessage(rawText: string, status: number): string {
  try {
    const parsed = JSON.parse(rawText) as Record<string, unknown>;
    for (const key of ["error_description", "Message", "message"]) {
      const candidate = nonEmptyString(parsed[key]);
      if (candidate) {
        return candidate;
      }
    }
    const errorModel = (parsed.ErrorModel ?? parsed.errorModel) as Record<string, unknown> | undefined;
    if (errorModel && typeof errorModel === "object") {
      for (const key of ["Message", "message"]) {
        const candidate = nonEmptyString(errorModel[key]);
        if (candidate) {
          return candidate;
        }
      }
    }
    const validation = (parsed.ValidationErrors ?? parsed.validationErrors) as
      | Record<string, unknown>
      | undefined;
    if (validation && typeof validation === "object") {
      for (const value of Object.values(validation)) {
        if (Array.isArray(value)) {
          for (const entry of value) {
            const candidate = nonEmptyString(entry);
            if (candidate) {
              return candidate;
            }
          }
        }
      }
    }
    const fallbackError = nonEmptyString(parsed.error);
    if (fallbackError) {
      return fallbackError;
    }
  } catch {
  }
  const trimmed = rawText.trim();
  if (trimmed.length > 0) {
    return trimmed.slice(0, 256);
  }
  return `HTTP ${status}`;
}

function parseTwoFactorChallenge(rawText: string): TwoFactorChallenge | null {
  let parsed: Record<string, unknown>;
  try {
    parsed = JSON.parse(rawText) as Record<string, unknown>;
  } catch {
    return null;
  }
  const rawProviders = parsed.TwoFactorProviders ?? parsed.twoFactorProviders;
  if (!Array.isArray(rawProviders)) {
    return null;
  }
  const providers: number[] = [];
  for (const entry of rawProviders) {
    if (typeof entry === "number" && Number.isInteger(entry)) {
      providers.push(entry);
    } else if (typeof entry === "string" && entry.trim().length > 0) {
      const code = Number(entry);
      if (Number.isInteger(code)) {
        providers.push(code);
      }
    }
  }
  if (providers.length === 0) {
    return null;
  }

  const rawProviderData = parsed.TwoFactorProviders2 ?? parsed.twoFactorProviders2;
  const providerData =
    rawProviderData && typeof rawProviderData === "object" && !Array.isArray(rawProviderData)
      ? (rawProviderData as Record<string, unknown>)
      : {};

  return {
    providers,
    providerData,
    error: nonEmptyString(parsed.error),
    errorDescription: nonEmptyString(parsed.error_description),
    supportsTotp: providers.includes(0),
  };
}

function mapHttpError(
  status: number,
  rawText: string,
  oauthEndpoint: boolean,
  extraSecrets: readonly string[] = [],
): VaultError {
  const message = extractErrorMessage(rawText, status);
  if (status === 401 || status === 403 || (oauthEndpoint && status === 400)) {
    return new VaultError("authFailed", message, extraSecrets);
  }
  if (status === 409) {
    return new VaultError("conflict", message, extraSecrets);
  }
  return new VaultError("networkError", `Server error (${status}): ${message}`, extraSecrets);
}

function parseTokenSession(raw: Record<string, unknown>, extraSecrets: readonly string[]): HttpAuthSession {
  const accessToken = nonEmptyString(raw.access_token);
  if (!accessToken) {
    throw new VaultError("networkError", "Token response missing access_token", extraSecrets);
  }
  const expiresIn = typeof raw.expires_in === "number" ? raw.expires_in : 3600;
  const tokenType = nonEmptyString(raw.token_type) ?? "Bearer";
  const refreshToken = nonEmptyString(raw.refresh_token);
  const encryptedUserKey = nonEmptyString(raw.Key ?? raw.key);
  const privateKey = nonEmptyString(raw.PrivateKey ?? raw.privateKey);
  const twoFactorToken = nonEmptyString(raw.TwoFactorToken ?? raw.twoFactorToken);
  const kdf = parseKdfFromWire(raw);

  return {
    accessToken,
    tokenType,
    expiresIn,
    refreshToken,
    encryptedUserKey,
    privateKey,
    twoFactorToken,
    kdf,
  };
}

export class VaultwardenHttpClient {
  private readonly baseUrl: URL;
  private readonly fetchFn: typeof fetch;
  private readonly timeoutMs: number;
  private readonly clientId: string;

  constructor(baseUrl: string, options: HttpClientOptions = {}) {
    this.baseUrl = normalizeServerUrl(baseUrl);
    const resolvedFetch = options.fetchImpl ?? globalThis.fetch;
    if (typeof resolvedFetch !== "function") {
      throw new VaultError("networkError", "fetch API is unavailable");
    }
    this.fetchFn = resolvedFetch;
    this.timeoutMs = options.timeoutMs ?? DEFAULT_HTTP_TIMEOUT_MS;
    this.clientId = options.clientId ?? "browser";
  }

  getNormalizedBaseUrl(): string {
    return this.baseUrl.toString().replace(/\/+$/, "");
  }

  private async requestText(
    segments: readonly string[],
    init: RequestInit,
    extraSecrets: readonly string[] = [],
  ): Promise<{ status: number; text: string }> {
    const url = buildEndpointUrl(this.baseUrl, segments);
    const controller = new AbortController();
    const timer = setTimeout(() => {
      controller.abort();
    }, this.timeoutMs);

    try {
      const fetchFn = this.fetchFn;
      const response = await fetchFn(url, {
        ...init,
        signal: controller.signal,
      });
      const text = await response.text();
      return { status: response.status, text };
    } catch (error) {
      throw new VaultError("networkError", safeErrorMessage(error, extraSecrets), extraSecrets);
    } finally {
      clearTimeout(timer);
    }
  }

  async prelogin(email: string): Promise<KdfConfig> {
    const normalized = normalizeEmail(email);
    if (!normalized) {
      throw new VaultError("invalidRequest", "Email cannot be empty");
    }
    const { status, text } = await this.requestText(
      ["identity", "accounts", "prelogin"],
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify({ email: normalized }),
      },
    );
    if (status < 200 || status >= 300) {
      throw mapHttpError(status, text, false);
    }
    let parsed: Record<string, unknown>;
    try {
      parsed = JSON.parse(text) as Record<string, unknown>;
    } catch {
      throw new VaultError("networkError", "Invalid JSON in prelogin response");
    }
    const kdf = parseKdfFromWire(parsed);
    if (!kdf) {
      throw new VaultError("networkError", "Prelogin response missing KDF configuration");
    }
    return kdf;
  }

  async login(params: HttpLoginParams): Promise<HttpLoginOutcome> {
    const normalized = normalizeEmail(params.email);
    if (!normalized) {
      throw new VaultError("invalidRequest", "Email cannot be empty");
    }
    if (!params.masterPasswordHash) {
      throw new VaultError("invalidRequest", "Master password hash cannot be empty");
    }
    const extraSecrets = [
      params.masterPasswordHash,
      params.twoFactor?.token ?? "",
    ].filter((s) => s.length > 0);

    const form = new URLSearchParams();
    form.set("grant_type", "password");
    form.set("username", normalized);
    form.set("password", params.masterPasswordHash);
    form.set("scope", "api offline_access");
    form.set("client_id", this.clientId);
    form.set("deviceType", CHROME_EXTENSION_DEVICE_TYPE);
    form.set("deviceIdentifier", params.deviceIdentifier);
    form.set("deviceName", params.deviceName);

    if (params.twoFactor) {
      if (!params.twoFactor.token) {
        throw new VaultError("invalidRequest", "Two-factor token cannot be empty");
      }
      form.set("twoFactorProvider", String(params.twoFactor.provider));
      form.set("twoFactorToken", params.twoFactor.token);
      if (params.twoFactor.remember) {
        form.set("twoFactorRemember", "1");
      }
    }

    const { status, text } = await this.requestText(
      ["identity", "connect", "token"],
      {
        method: "POST",
        headers: {
          "Content-Type": "application/x-www-form-urlencoded",
          Accept: "application/json",
        },
        body: form.toString(),
      },
      extraSecrets,
    );

    if (status >= 200 && status < 300) {
      let parsed: Record<string, unknown>;
      try {
        parsed = JSON.parse(text) as Record<string, unknown>;
      } catch {
        throw new VaultError("networkError", "Invalid JSON in token response", extraSecrets);
      }
      return {
        kind: "authenticated",
        session: parseTokenSession(parsed, extraSecrets),
      };
    }

    if (status === 400) {
      const challenge = parseTwoFactorChallenge(text);
      if (challenge) {
        return { kind: "twoFactorRequired", challenge };
      }
    }

    throw mapHttpError(status, text, true, extraSecrets);
  }

  async refreshToken(refreshToken: string): Promise<HttpAuthSession> {
    if (!refreshToken) {
      throw new VaultError("invalidRequest", "Refresh token cannot be empty");
    }
    const form = new URLSearchParams();
    form.set("grant_type", "refresh_token");
    form.set("refresh_token", refreshToken);

    const { status, text } = await this.requestText(
      ["identity", "connect", "token"],
      {
        method: "POST",
        headers: {
          "Content-Type": "application/x-www-form-urlencoded",
          Accept: "application/json",
        },
        body: form.toString(),
      },
      [refreshToken],
    );

    if (status < 200 || status >= 300) {
      throw mapHttpError(status, text, true, [refreshToken]);
    }
    let parsed: Record<string, unknown>;
    try {
      parsed = JSON.parse(text) as Record<string, unknown>;
    } catch {
      throw new VaultError("networkError", "Invalid JSON in refresh token response", [refreshToken]);
    }
    return parseTokenSession(parsed, [refreshToken]);
  }

  async sync(accessToken: string): Promise<WireSyncResponse> {
    if (!accessToken) {
      throw new VaultError("invalidRequest", "Access token cannot be empty");
    }
    const { status, text } = await this.requestText(
      ["api", "sync"],
      {
        method: "GET",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          Accept: "application/json",
        },
      },
      [accessToken],
    );
    if (status < 200 || status >= 300) {
      throw mapHttpError(status, text, false, [accessToken]);
    }
    try {
      return JSON.parse(text) as WireSyncResponse;
    } catch {
      throw new VaultError("networkError", "Invalid JSON in sync response", [accessToken]);
    }
  }

  async createCipher(accessToken: string, cipher: WireCipherRequest): Promise<WireCipher> {
    if (!accessToken) {
      throw new VaultError("invalidRequest", "Access token cannot be empty");
    }
    const { status, text } = await this.requestText(
      ["api", "ciphers"],
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify(cipher),
      },
      [accessToken],
    );
    if (status < 200 || status >= 300) {
      throw mapHttpError(status, text, false, [accessToken]);
    }
    try {
      return JSON.parse(text) as WireCipher;
    } catch {
      throw new VaultError("networkError", "Invalid JSON in create cipher response", [accessToken]);
    }
  }

  async updateCipher(
    accessToken: string,
    cipherId: string,
    cipher: WireCipherRequest,
  ): Promise<WireCipher> {
    if (!accessToken) {
      throw new VaultError("invalidRequest", "Access token cannot be empty");
    }
    const trimmedId = cipherId.trim();
    if (!trimmedId) {
      throw new VaultError("invalidRequest", "Cipher id cannot be empty");
    }
    const { status, text } = await this.requestText(
      ["api", "ciphers", trimmedId],
      {
        method: "PUT",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
          Accept: "application/json",
        },
        body: JSON.stringify(cipher),
      },
      [accessToken],
    );
    if (status < 200 || status >= 300) {
      throw mapHttpError(status, text, false, [accessToken]);
    }
    try {
      return JSON.parse(text) as WireCipher;
    } catch {
      throw new VaultError("networkError", "Invalid JSON in update cipher response", [accessToken]);
    }
  }
}
