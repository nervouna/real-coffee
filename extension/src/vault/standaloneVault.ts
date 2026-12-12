import {
  VaultError,
  requiresReprompt,
  type KdfConfig,
  type NewApiCredential,
  type NewVaultItem,
  type PasskeyAssertParams,
  type PasskeyAssertResult,
  type PasskeyCreateParams,
  type PasskeyCreateResult,
  type PasskeyListParams,
  type PasskeySummary,
  type PassphraseOptions,
  type PasswordOptions,
  type SignInResult,
  type SyncResult,
  type TotpCode,
  type UpdateVaultItem,
  type UriMatchMode,
  type VaultErrorCode,
  type VaultFolder,
  type VaultItem,
  type VaultItemSummary,
  type VaultLogin,
  type VaultStatus,
  type WatchtowerReport,
} from "../shared/types.ts";
import {
  WasmClient,
  WasmError,
  cipherTypeToCode,
  fieldTypeToCode,
  fromWasmNewVaultItem,
  fromWasmTotpCode,
  fromWasmVaultItem,
  toWasmNewVaultItem,
  toWasmVaultItem,
  type WasmFrecencyEntry,
  type WasmSearchHit,
  type WasmVaultProfile,
  type WasmVaultState,
  type WireCipher,
  type WireSyncResponse,
} from "../wasm/client.ts";
import { vaultItemSubtitle } from "../wasm/subtitle.ts";
import {
  VaultwardenHttpClient,
  normalizeEmail,
  type HttpAuthSession,
} from "./httpClient.ts";
import {
  createDefaultLocalStorage,
  createDefaultSessionStorage,
  decryptJsonWithUserKey,
  decryptLegacyTokenBlobForMigration,
  encryptJsonWithUserKey,
  type EncryptedBlob,
  type StorageAreaLike,
} from "./storage.ts";

const ACCOUNT_STORAGE_KEY = "rc.standalone.account.v1";
const CACHE_STORAGE_KEY = "rc.standalone.cache.v1";
const TOKENS_STORAGE_KEY = "rc.standalone.tokens.v1";
const FRECENCY_STORAGE_KEY = "rc.standalone.frecency.v1";
const REMEMBER_STORAGE_KEY = "rc.standalone.remember.v1";
const SESSION_KEY_STORAGE_KEY = "rc.standalone.session.v2";
const LEGACY_SESSION_KEY_STORAGE_KEY = "rc.standalone.session.v1";
const DEVICE_STORAGE_KEY = "rc.standalone.device.v1";

interface StoredAccount {
  baseUrl: string;
  email: string;
  userId: string | null;
  kdf: KdfConfig;
  encryptedUserKey: string;
  verifier: string;
  deviceIdentifier: string;
  lastSyncAt: string | null;
  lastSyncAtMs: number | null;
}

interface StoredTokens {
  accessToken: string;
  refreshToken: string | null;
}

interface StoredSessionMaterial {
  userKey: string;
}

interface UnlockedContext {
  account: StoredAccount;
  state: WasmVaultState;
  items: VaultItem[];
  folders: VaultFolder[];
  profile: WasmVaultProfile | null;
  syncPayload: WireSyncResponse | null;
  tokens: StoredTokens | null;
}

export interface StandaloneSignInParams {
  baseUrl: string;
  email: string;
  masterPassword: string;
  twoFactor?: {
    provider: number;
    token: string;
    remember?: boolean;
  };
}

export interface StandaloneVaultOptions {
  wasm: WasmClient;
  localStorage?: StorageAreaLike;
  sessionStorage?: StorageAreaLike;
  fetchImpl?: typeof fetch;
  nowMs?: () => number;
  deviceName?: string;
}

function mapWasmError(error: unknown, extraSecrets: readonly string[] = []): VaultError {
  if (error instanceof VaultError) {
    return error;
  }
  if (error instanceof WasmError) {
    let code: VaultErrorCode;
    switch (error.code) {
      case "invalid_input":
        code = "invalidRequest";
        break;
      case "auth":
      case "crypto":
        code = "authFailed";
        break;
      case "vault_locked":
        code = "locked";
        break;
      case "signed_out":
        code = "notSignedIn";
        break;
      case "conflict":
        code = "conflict";
        break;
      case "not_found":
        code = "notFound";
        break;
      case "network":
        code = "networkError";
        break;
      default:
        code = "internalError";
        break;
    }
    return new VaultError(code, error.message, extraSecrets);
  }
  const msg = error instanceof Error ? error.message : "Internal error";
  return new VaultError("internalError", msg, extraSecrets);
}

function extractJwtSubject(jwt: string): string | null {
  const parts = jwt.split(".");
  const payloadPart = parts[1];
  if (!payloadPart) {
    return null;
  }
  try {
    const padded = payloadPart.replace(/-/g, "+").replace(/_/g, "/");
    const decoded = atob(padded.padEnd(padded.length + ((4 - (padded.length % 4)) % 4), "="));
    const obj = JSON.parse(decoded) as Record<string, unknown>;
    return typeof obj.sub === "string" && obj.sub.trim().length > 0 ? obj.sub : null;
  } catch {
    return null;
  }
}

function makeSummaryFromHit(hit: WasmSearchHit): VaultItemSummary {
  const item = fromWasmVaultItem(hit.item);
  const uris = item.login?.uris ?? [];
  const hasTotp = Boolean(item.login?.totp && item.login.totp.trim().length > 0);
  const username = item.login?.username ?? item.identity?.username ?? item.identity?.email ?? null;
  return {
    id: item.id,
    name: item.name,
    cipherType: item.cipherType,
    folderId: item.folderId,
    favorite: item.favorite,
    reprompt: item.reprompt,
    username,
    subtitle: vaultItemSubtitle(item),
    uris,
    hasTotp,
    score: hit.score,
    domainMatched: hit.domainMatched,
    matchedFields: hit.matchedFields,
    ...(item.isApiCredential === true ? { isApiCredential: true } : {}),
  };
}

function kdfEqual(a: KdfConfig, b: KdfConfig): boolean {
  if (a.type !== b.type || a.iterations !== b.iterations) {
    return false;
  }
  if (a.type === "argon2id" && b.type === "argon2id") {
    return a.memoryMb === b.memoryMb && a.parallelism === b.parallelism;
  }
  return true;
}

function mergeUpdatedItem(existing: VaultItem, update: UpdateVaultItem): VaultItem {
  const nextName = update.name !== undefined ? update.name.trim() : existing.name;
  if (!nextName) {
    throw new VaultError("invalidRequest", "Item name cannot be empty");
  }

  let nextLogin: VaultLogin | null = existing.login;
  if (update.login !== undefined) {
    if (update.login === null) {
      nextLogin = null;
    } else {
      const prev = existing.login;
      const uris = update.login.uris
        ? update.login.uris.map((u) => ({
            uri: u.uri ?? null,
            matchType: u.matchType ?? null,
          }))
        : (prev?.uris ?? []);
      nextLogin = {
        username: update.login.username !== undefined ? update.login.username : (prev?.username ?? null),
        password: update.login.password !== undefined ? update.login.password : (prev?.password ?? null),
        totp: update.login.totp !== undefined ? update.login.totp : (prev?.totp ?? null),
        uris,
        passwordRevisionDate:
          update.login.passwordRevisionDate !== undefined
            ? update.login.passwordRevisionDate
            : (prev?.passwordRevisionDate ?? null),
        fido2Credentials:
          update.login.fido2Credentials !== undefined
            ? update.login.fido2Credentials
            : (prev?.fido2Credentials ?? []),
      };
    }
  }

  const nextFields =
    update.fields !== undefined
      ? update.fields.map((f) => ({
          name: f.name ?? null,
          fieldType: f.fieldType,
          value: f.value ?? null,
          linkedId: f.linkedId ?? null,
        }))
      : existing.fields;

  const nextCard =
    update.card !== undefined
      ? update.card === null
        ? null
        : {
            cardholderName: update.card.cardholderName ?? existing.card?.cardholderName ?? null,
            brand: update.card.brand ?? existing.card?.brand ?? null,
            number: update.card.number ?? existing.card?.number ?? null,
            expMonth: update.card.expMonth ?? existing.card?.expMonth ?? null,
            expYear: update.card.expYear ?? existing.card?.expYear ?? null,
            code: update.card.code ?? existing.card?.code ?? null,
          }
      : existing.card;

  const nextIdentity =
    update.identity !== undefined
      ? update.identity === null
        ? null
        : {
            title: update.identity.title ?? existing.identity?.title ?? null,
            firstName: update.identity.firstName ?? existing.identity?.firstName ?? null,
            middleName: update.identity.middleName ?? existing.identity?.middleName ?? null,
            lastName: update.identity.lastName ?? existing.identity?.lastName ?? null,
            address1: update.identity.address1 ?? existing.identity?.address1 ?? null,
            address2: update.identity.address2 ?? existing.identity?.address2 ?? null,
            address3: update.identity.address3 ?? existing.identity?.address3 ?? null,
            city: update.identity.city ?? existing.identity?.city ?? null,
            state: update.identity.state ?? existing.identity?.state ?? null,
            postalCode: update.identity.postalCode ?? existing.identity?.postalCode ?? null,
            country: update.identity.country ?? existing.identity?.country ?? null,
            company: update.identity.company ?? existing.identity?.company ?? null,
            email: update.identity.email ?? existing.identity?.email ?? null,
            phone: update.identity.phone ?? existing.identity?.phone ?? null,
            ssn: update.identity.ssn ?? existing.identity?.ssn ?? null,
            username: update.identity.username ?? existing.identity?.username ?? null,
            passportNumber:
              update.identity.passportNumber ?? existing.identity?.passportNumber ?? null,
            licenseNumber:
              update.identity.licenseNumber ?? existing.identity?.licenseNumber ?? null,
          }
      : existing.identity;

  return {
    ...existing,
    name: nextName,
    folderId: update.folderId !== undefined ? update.folderId : existing.folderId,
    notes: update.notes !== undefined ? update.notes : existing.notes,
    favorite: update.favorite !== undefined ? update.favorite : existing.favorite,
    reprompt: update.reprompt !== undefined ? update.reprompt : existing.reprompt,
    fields: nextFields,
    login: nextLogin,
    secureNote: update.secureNote !== undefined ? update.secureNote : existing.secureNote,
    card: nextCard,
    identity: nextIdentity,
  };
}

export class StandaloneVault {
  private readonly wasm: WasmClient;
  private readonly localStorage: StorageAreaLike;
  private readonly sessionStorage: StorageAreaLike;
  private readonly fetchImpl: typeof fetch | undefined;
  private readonly nowMs: () => number;
  private readonly deviceName: string;
  private unlocked: UnlockedContext | null = null;
  private syncInFlight: Promise<SyncResult> | null = null;
  private deviceIdentifierPending: Promise<string> | null = null;

  constructor(options: StandaloneVaultOptions) {
    this.wasm = options.wasm;
    this.localStorage = options.localStorage ?? createDefaultLocalStorage();
    this.sessionStorage = options.sessionStorage ?? createDefaultSessionStorage();
    this.fetchImpl = options.fetchImpl;
    this.nowMs = options.nowMs ?? (() => Date.now());
    this.deviceName = options.deviceName ?? "real-coffee-chrome";
  }

  private createHttpClient(baseUrl: string): VaultwardenHttpClient {
    return new VaultwardenHttpClient(baseUrl, { fetchImpl: this.fetchImpl });
  }

  private async loadStoredAccount(): Promise<StoredAccount | null> {
    const res = await this.localStorage.get<Record<string, unknown>>(ACCOUNT_STORAGE_KEY);
    const account = res[ACCOUNT_STORAGE_KEY] as StoredAccount | undefined;
    return account ?? null;
  }

  private async saveStoredAccount(account: StoredAccount): Promise<void> {
    await this.localStorage.set({ [ACCOUNT_STORAGE_KEY]: account });
  }

  private async loadStoredCache(): Promise<WireSyncResponse | null> {
    const res = await this.localStorage.get<Record<string, unknown>>(CACHE_STORAGE_KEY);
    const cache = res[CACHE_STORAGE_KEY] as WireSyncResponse | undefined;
    return cache ?? null;
  }

  private async saveStoredCache(syncPayload: WireSyncResponse): Promise<void> {
    await this.localStorage.set({ [CACHE_STORAGE_KEY]: syncPayload });
  }

  private async loadStoredFrecency(): Promise<Record<string, WasmFrecencyEntry>> {
    const res = await this.localStorage.get<Record<string, unknown>>(FRECENCY_STORAGE_KEY);
    const map = res[FRECENCY_STORAGE_KEY] as Record<string, WasmFrecencyEntry> | undefined;
    return map ?? {};
  }

  private async recordUsage(itemId: string): Promise<void> {
    const map = await this.loadStoredFrecency();
    const existing = map[itemId];
    const nowUnixSecs = Math.floor(this.nowMs() / 1000);
    map[itemId] = {
      useCount: (existing?.useCount ?? 0) + 1,
      lastUsedUnixSecs: nowUnixSecs,
    };
    await this.localStorage.set({ [FRECENCY_STORAGE_KEY]: map });
  }

  private getDeviceIdentifier(): Promise<string> {
    if (!this.deviceIdentifierPending) {
      const pending = (async () => {
        const res = await this.localStorage.get<Record<string, unknown>>(DEVICE_STORAGE_KEY);
        const existing = res[DEVICE_STORAGE_KEY];
        if (typeof existing === "string" && existing.length > 0) {
          return existing;
        }
        const created = crypto.randomUUID();
        await this.localStorage.set({ [DEVICE_STORAGE_KEY]: created });
        return created;
      })();
      pending.catch(() => {
        if (this.deviceIdentifierPending === pending) {
          this.deviceIdentifierPending = null;
        }
      });
      this.deviceIdentifierPending = pending;
    }
    return this.deviceIdentifierPending;
  }

  private assertCurrent(ctx: UnlockedContext): void {
    if (this.unlocked !== ctx) {
      throw new VaultError(
        this.unlocked ? "conflict" : "locked",
        "Vault session changed during the operation; result discarded",
      );
    }
  }

  private async commitCache(ctx: UnlockedContext, syncPayload: WireSyncResponse): Promise<void> {
    this.assertCurrent(ctx);
    await this.localStorage.set({ [CACHE_STORAGE_KEY]: syncPayload });
  }

  private resetSession(next: UnlockedContext | null): void {
    this.unlocked = next;
    this.syncInFlight = null;
  }

  private async loadRememberToken(accountKey: string): Promise<string | null> {
    const res = await this.localStorage.get<Record<string, unknown>>(REMEMBER_STORAGE_KEY);
    const map = res[REMEMBER_STORAGE_KEY] as Record<string, string> | undefined;
    return map?.[accountKey] ?? null;
  }

  private async saveRememberToken(accountKey: string, token: string): Promise<void> {
    const res = await this.localStorage.get<Record<string, unknown>>(REMEMBER_STORAGE_KEY);
    const map = (res[REMEMBER_STORAGE_KEY] as Record<string, string> | undefined) ?? {};
    map[accountKey] = token;
    await this.localStorage.set({ [REMEMBER_STORAGE_KEY]: map });
  }

  private async saveEncryptedTokens(userKeyB64: string, tokens: StoredTokens): Promise<void> {
    const blob = await encryptJsonWithUserKey(userKeyB64, tokens);
    await this.localStorage.set({ [TOKENS_STORAGE_KEY]: blob });
  }

  private async loadEncryptedTokens(userKeyB64: string): Promise<StoredTokens | null> {
    const res = await this.localStorage.get<Record<string, unknown>>(TOKENS_STORAGE_KEY);
    const blob = res[TOKENS_STORAGE_KEY] as EncryptedBlob | undefined;
    if (!blob) {
      return null;
    }
    const isLegacy = typeof blob.saltB64 !== "string" || blob.saltB64.length === 0;
    let tokens: StoredTokens;
    try {
      tokens = isLegacy
        ? await decryptLegacyTokenBlobForMigration<StoredTokens>(userKeyB64, blob)
        : await decryptJsonWithUserKey<StoredTokens>(userKeyB64, blob);
    } catch {
      await this.signOut();
      throw new VaultError("notSignedIn", "Stored session could not be read; sign in again");
    }
    if (isLegacy) {
      await this.saveEncryptedTokens(userKeyB64, tokens);
    }
    return tokens;
  }

  private async saveSessionMaterial(userKeyB64: string): Promise<void> {
    const material: StoredSessionMaterial = { userKey: userKeyB64 };
    await this.sessionStorage.set({ [SESSION_KEY_STORAGE_KEY]: material });
  }

  private async tryRestoreSession(): Promise<UnlockedContext | null> {
    if (this.unlocked) {
      return this.unlocked;
    }
    const account = await this.loadStoredAccount();
    if (!account) {
      return null;
    }
    const sessionRes = await this.sessionStorage.get<Record<string, unknown>>(
      SESSION_KEY_STORAGE_KEY,
    );
    const sessionMaterial = sessionRes[SESSION_KEY_STORAGE_KEY] as
      | StoredSessionMaterial
      | undefined;
    if (typeof sessionMaterial?.userKey !== "string" || sessionMaterial.userKey.length === 0) {
      return null;
    }

    try {
      const unwrapped = await this.wasm.unlockWithKeys({
        userKey: sessionMaterial.userKey,
        verifier: account.verifier,
      });
      const syncPayload = await this.loadStoredCache();
      let items: VaultItem[] = [];
      let folders: VaultFolder[] = [];
      let profile: WasmVaultProfile | null = null;
      if (syncPayload) {
        const decrypted = await this.wasm.decryptSyncPayload({
          state: unwrapped.state,
          sync: syncPayload,
        });
        items = decrypted.items.map(fromWasmVaultItem);
        folders = decrypted.folders;
        profile = decrypted.profile;
      }
      const tokens = await this.loadEncryptedTokens(unwrapped.userKey);
      if (this.unlocked) {
        return this.unlocked;
      }
      this.unlocked = {
        account,
        state: unwrapped.state,
        items,
        folders,
        profile,
        syncPayload,
        tokens,
      };
      return this.unlocked;
    } catch {
      await this.sessionStorage.remove(SESSION_KEY_STORAGE_KEY);
      return null;
    }
  }

  private async ensureUnlocked(): Promise<UnlockedContext> {
    const account = await this.loadStoredAccount();
    if (!account) {
      this.unlocked = null;
      throw new VaultError("notSignedIn", "Account is signed out");
    }
    const restored = await this.tryRestoreSession();
    if (!restored) {
      throw new VaultError("locked", "Vault is locked");
    }
    return restored;
  }

  async getStatus(nativeAvailable = false): Promise<VaultStatus> {
    const account = await this.loadStoredAccount();
    let version: string | null = null;
    try {
      version = (await this.wasm.version()).version;
    } catch {
      version = null;
    }

    if (!account) {
      this.unlocked = null;
      return {
        status: "signedOut",
        transport: "wasm",
        nativeAvailable,
        email: null,
        baseUrl: null,
        canUnlockWithBiometrics: false,
        lastSyncAt: null,
        version,
      };
    }

    const restored = await this.tryRestoreSession();
    if (!restored && !(await this.loadStoredAccount())) {
      return this.getStatus(nativeAvailable);
    }
    return {
      status: restored ? "unlocked" : "locked",
      transport: "wasm",
      nativeAvailable,
      email: account.email,
      baseUrl: account.baseUrl,
      canUnlockWithBiometrics: false,
      lastSyncAt: account.lastSyncAt,
      version,
    };
  }

  async signIn(params: StandaloneSignInParams): Promise<SignInResult> {
    const normalizedEmail = normalizeEmail(params.email);
    if (!normalizedEmail) {
      throw new VaultError("invalidRequest", "Email cannot be empty");
    }
    if (!params.masterPassword) {
      throw new VaultError("invalidRequest", "Master password cannot be empty");
    }

    const http = this.createHttpClient(params.baseUrl);
    const normalizedBaseUrl = http.getNormalizedBaseUrl();
    const accountKey = `${normalizedBaseUrl}|${normalizedEmail}`;
    const deviceIdentifier = await this.getDeviceIdentifier();

    const preloginKdf = await http.prelogin(normalizedEmail);
    let proof = await this.wasm
      .deriveLoginProof({
        email: normalizedEmail,
        masterPassword: params.masterPassword,
        kdf: preloginKdf,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [params.masterPassword]);
      });

    let effectiveTwoFactor = params.twoFactor;
    if (!effectiveTwoFactor) {
      const rememberedToken = await this.loadRememberToken(accountKey);
      if (rememberedToken) {
        effectiveTwoFactor = { provider: 5, token: rememberedToken, remember: false };
      }
    }

    const loginOutcome = await http.login({
      email: normalizedEmail,
      masterPasswordHash: proof.masterPasswordHash,
      deviceIdentifier,
      deviceName: this.deviceName,
      twoFactor: effectiveTwoFactor,
    });

    if (loginOutcome.kind === "twoFactorRequired") {
      return {
        status: "twoFactorRequired",
        challenge: loginOutcome.challenge,
      };
    }

    const session: HttpAuthSession = loginOutcome.session;
    const effectiveKdf = session.kdf ?? preloginKdf;
    if (!kdfEqual(effectiveKdf, preloginKdf)) {
      proof = await this.wasm
        .deriveLoginProof({
          email: normalizedEmail,
          masterPassword: params.masterPassword,
          kdf: effectiveKdf,
        })
        .catch((err: unknown) => {
          throw mapWasmError(err, [params.masterPassword]);
        });
    }

    let encryptedUserKey = session.encryptedUserKey;
    let initialSync: WireSyncResponse | null = null;
    if (!encryptedUserKey) {
      initialSync = await http.sync(session.accessToken);
      encryptedUserKey = initialSync.profile?.key ?? null;
    }
    if (!encryptedUserKey) {
      throw new VaultError("authFailed", "Server response missing encrypted user key");
    }

    const unlockedKeys = await this.wasm
      .unlockWithKeys({
        stretchedKey: proof.stretchedKey,
        protectedKey: encryptedUserKey,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [params.masterPassword]);
      });

    const userId =
      initialSync?.profile?.id ?? extractJwtSubject(session.accessToken);

    let lastSyncAt: string | null = null;
    let lastSyncAtMs: number | null = null;
    let items: VaultItem[] = [];
    let folders: VaultFolder[] = [];
    let profile: WasmVaultProfile | null = null;

    if (initialSync) {
      const decrypted = await this.wasm.decryptSyncPayload({
        state: unlockedKeys.state,
        sync: initialSync,
      });
      items = decrypted.items.map(fromWasmVaultItem);
      folders = decrypted.folders;
      profile = decrypted.profile;
      lastSyncAtMs = this.nowMs();
      lastSyncAt = new Date(lastSyncAtMs).toISOString();
      await this.saveStoredCache(initialSync);
    }

    const account: StoredAccount = {
      baseUrl: normalizedBaseUrl,
      email: normalizedEmail,
      userId,
      kdf: effectiveKdf,
      encryptedUserKey,
      verifier: unlockedKeys.verifier,
      deviceIdentifier,
      lastSyncAt,
      lastSyncAtMs,
    };

    const tokens: StoredTokens = {
      accessToken: session.accessToken,
      refreshToken: session.refreshToken,
    };

    await this.saveStoredAccount(account);
    await this.saveEncryptedTokens(unlockedKeys.userKey, tokens);
    await this.saveSessionMaterial(unlockedKeys.userKey);

    if (session.twoFactorToken && params.twoFactor?.remember) {
      await this.saveRememberToken(accountKey, session.twoFactorToken);
    }

    this.resetSession({
      account,
      state: unlockedKeys.state,
      items,
      folders,
      profile,
      syncPayload: initialSync,
      tokens,
    });

    const vaultStatus = await this.getStatus();
    return { status: "unlocked", vaultStatus };
  }

  async unlockWithPassword(masterPassword: string): Promise<VaultStatus> {
    if (!masterPassword) {
      throw new VaultError("invalidRequest", "Master password cannot be empty");
    }
    const account = await this.loadStoredAccount();
    if (!account) {
      throw new VaultError("notSignedIn", "Account is signed out");
    }

    const proof = await this.wasm
      .deriveLoginProof({
        email: account.email,
        masterPassword,
        kdf: account.kdf,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [masterPassword]);
      });

    const unlockedKeys = await this.wasm
      .unlockWithKeys({
        stretchedKey: proof.stretchedKey,
        protectedKey: account.encryptedUserKey,
        verifier: account.verifier,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [masterPassword]);
      });

    const syncPayload = await this.loadStoredCache();
    let items: VaultItem[] = [];
    let folders: VaultFolder[] = [];
    let profile: WasmVaultProfile | null = null;
    if (syncPayload) {
      const decrypted = await this.wasm.decryptSyncPayload({
        state: unlockedKeys.state,
        sync: syncPayload,
      });
      items = decrypted.items.map(fromWasmVaultItem);
      folders = decrypted.folders;
      profile = decrypted.profile;
    }
    const tokens = await this.loadEncryptedTokens(unlockedKeys.userKey);
    await this.saveSessionMaterial(unlockedKeys.userKey);

    this.resetSession({
      account,
      state: unlockedKeys.state,
      items,
      folders,
      profile,
      syncPayload,
      tokens,
    });

    return this.getStatus();
  }

  async verifyMasterPassword(masterPassword: string): Promise<void> {
    if (!masterPassword) {
      throw new VaultError("invalidRequest", "Master password cannot be empty");
    }
    const ctx = await this.ensureUnlocked();
    const proof = await this.wasm
      .deriveLoginProof({
        email: ctx.account.email,
        masterPassword,
        kdf: ctx.account.kdf,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [masterPassword]);
      });
    await this.wasm
      .unlockWithKeys({
        stretchedKey: proof.stretchedKey,
        protectedKey: ctx.account.encryptedUserKey,
        verifier: ctx.account.verifier,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, [masterPassword]);
      });
  }

  async lock(): Promise<VaultStatus> {
    const account = await this.loadStoredAccount();
    this.resetSession(null);
    await this.sessionStorage.remove([SESSION_KEY_STORAGE_KEY, LEGACY_SESSION_KEY_STORAGE_KEY]);
    if (!account) {
      throw new VaultError("notSignedIn", "Account is signed out");
    }
    return this.getStatus();
  }

  async signOut(): Promise<VaultStatus> {
    this.resetSession(null);
    await this.sessionStorage.remove([SESSION_KEY_STORAGE_KEY, LEGACY_SESSION_KEY_STORAGE_KEY]);
    await this.localStorage.remove([
      ACCOUNT_STORAGE_KEY,
      CACHE_STORAGE_KEY,
      TOKENS_STORAGE_KEY,
      FRECENCY_STORAGE_KEY,
      REMEMBER_STORAGE_KEY,
    ]);
    return this.getStatus();
  }

  private async withAccessToken<T>(
    ctx: UnlockedContext,
    fn: (http: VaultwardenHttpClient, accessToken: string) => Promise<T>,
  ): Promise<T> {
    if (!ctx.tokens?.accessToken) {
      throw new VaultError("authFailed", "Missing access token; sign in required");
    }
    const http = this.createHttpClient(ctx.account.baseUrl);
    try {
      return await fn(http, ctx.tokens.accessToken);
    } catch (error) {
      if (
        error instanceof VaultError &&
        error.code === "authFailed" &&
        ctx.tokens.refreshToken
      ) {
        const refreshed = await http.refreshToken(ctx.tokens.refreshToken);
        const nextTokens: StoredTokens = {
          accessToken: refreshed.accessToken,
          refreshToken: refreshed.refreshToken ?? ctx.tokens.refreshToken,
        };
        const blob = await encryptJsonWithUserKey(ctx.state.userKey, nextTokens);
        this.assertCurrent(ctx);
        ctx.tokens = nextTokens;
        await this.localStorage.set({ [TOKENS_STORAGE_KEY]: blob });
        return await fn(http, nextTokens.accessToken);
      }
      throw error;
    }
  }

  async sync(): Promise<SyncResult> {
    if (this.syncInFlight) {
      return this.syncInFlight;
    }
    const run = this.performSync();
    this.syncInFlight = run;
    try {
      return await run;
    } finally {
      if (this.syncInFlight === run) {
        this.syncInFlight = null;
      }
    }
  }

  private async performSync(): Promise<SyncResult> {
    const ctx = await this.ensureUnlocked();
    const syncPayload = await this.withAccessToken(ctx, (http, token) => http.sync(token));
    const decrypted = await this.wasm
      .decryptSyncPayload({
        state: ctx.state,
        sync: syncPayload,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    const syncedAtMs = this.nowMs();
    const lastSyncAt = new Date(syncedAtMs).toISOString();
    const nextAccount: StoredAccount = {
      ...ctx.account,
      userId: decrypted.profile?.id ?? ctx.account.userId,
      email: decrypted.profile?.email ? normalizeEmail(decrypted.profile.email) : ctx.account.email,
      kdf: decrypted.profile?.kdf ?? ctx.account.kdf,
      encryptedUserKey: syncPayload.profile?.key ?? ctx.account.encryptedUserKey,
      lastSyncAt,
      lastSyncAtMs: syncedAtMs,
    };

    this.assertCurrent(ctx);
    ctx.account = nextAccount;
    ctx.syncPayload = syncPayload;
    ctx.items = decrypted.items.map(fromWasmVaultItem);
    ctx.folders = decrypted.folders;
    ctx.profile = decrypted.profile;

    await this.localStorage.set({
      [ACCOUNT_STORAGE_KEY]: nextAccount,
      [CACHE_STORAGE_KEY]: syncPayload,
    });

    return {
      ciphers: syncPayload.ciphers?.length ?? 0,
      folders: syncPayload.folders?.length ?? 0,
      collections: syncPayload.collections?.length ?? 0,
      syncedAtMs,
      lastSyncAt,
    };
  }

  async listItemsForUri(uri: string, matchMode?: UriMatchMode): Promise<VaultItemSummary[]> {
    const trimmed = uri.trim();
    if (!trimmed) {
      throw new VaultError("invalidRequest", "URI is required");
    }
    const ctx = await this.ensureUnlocked();
    const frecency = await this.loadStoredFrecency();
    const res = await this.wasm
      .searchItems({
        items: ctx.items.map(toWasmVaultItem),
        query: "",
        contextUri: trimmed,
        folders: ctx.folders,
        frecency,
        nowUnixSecs: Math.floor(this.nowMs() / 1000),
        defaultUriMatchMode: matchMode ?? "baseDomain",
        includeDeleted: false,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });
    return res.hits.filter((hit) => hit.domainMatched).map(makeSummaryFromHit);
  }

  async searchItems(
    query: string,
    contextUri?: string,
    includeDeleted = false,
  ): Promise<VaultItemSummary[]> {
    const ctx = await this.ensureUnlocked();
    const frecency = await this.loadStoredFrecency();
    const res = await this.wasm
      .searchItems({
        items: ctx.items.map(toWasmVaultItem),
        query,
        contextUri,
        folders: ctx.folders,
        frecency,
        nowUnixSecs: Math.floor(this.nowMs() / 1000),
        includeDeleted,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });
    return res.hits.map(makeSummaryFromHit);
  }

  async getItem(
    id: string,
    options: { recordUsage?: boolean; includeDeleted?: boolean } = {},
  ): Promise<VaultItem> {
    const trimmedId = id.trim();
    if (!trimmedId) {
      throw new VaultError("invalidRequest", "Item id is required");
    }
    const ctx = await this.ensureUnlocked();
    const includeDeleted = options.includeDeleted ?? false;
    const item = ctx.items.find(
      (entry) => entry.id === trimmedId && (includeDeleted || entry.deletedDate === null),
    );
    if (!item) {
      throw new VaultError("notFound", "Vault item not found");
    }
    if (options.recordUsage) {
      await this.recordUsage(item.id);
    }

    let totpCode: TotpCode | null = null;
    const rawTotp = item.login?.totp?.trim();
    if (rawTotp) {
      try {
        const wasmTotp = await this.wasm.generateTotp({
          rawSecret: rawTotp,
          timestampSecs: Math.floor(this.nowMs() / 1000),
        });
        totpCode = fromWasmTotpCode(wasmTotp);
      } catch {
        totpCode = null;
      }
    }

    return { ...item, totpCode };
  }

  async listFolders(): Promise<VaultFolder[]> {
    const ctx = await this.ensureUnlocked();
    return [...ctx.folders];
  }

  async generateTotp(params: {
    itemId?: string;
    id?: string;
    secret?: string;
    timestampSecs?: number;
  }): Promise<TotpCode> {
    const targetId = (params.itemId ?? params.id)?.trim();
    const timestampSecs = params.timestampSecs ?? Math.floor(this.nowMs() / 1000);

    if (targetId) {
      const ctx = await this.ensureUnlocked();
      const item = ctx.items.find((entry) => entry.id === targetId && entry.deletedDate === null);
      if (!item) {
        throw new VaultError("notFound", "Vault item not found");
      }
      const rawSecret = item.login?.totp?.trim();
      if (!rawSecret) {
        throw new VaultError("notFound", "Item does not have TOTP configured");
      }
      const wasmTotp = await this.wasm
        .generateTotp({ rawSecret, timestampSecs })
        .catch((err: unknown) => {
          throw mapWasmError(err, [rawSecret]);
        });
      return fromWasmTotpCode(wasmTotp);
    }

    const rawSecret = params.secret?.trim();
    if (!rawSecret) {
      throw new VaultError("invalidRequest", "Either itemId or secret is required");
    }
    const wasmTotp = await this.wasm
      .generateTotp({ rawSecret, timestampSecs })
      .catch((err: unknown) => {
        throw mapWasmError(err, [rawSecret]);
      });
    return fromWasmTotpCode(wasmTotp);
  }

  async buildApiCredential(request: NewApiCredential): Promise<NewVaultItem> {
    const name = request.name.trim();
    if (!name) {
      throw new VaultError("invalidRequest", "Item name cannot be empty");
    }
    const secrets = [
      request.login.password ?? "",
      request.login.totp ?? "",
      ...(request.extraFields ?? [])
        .filter((field) => field.fieldType === "hidden")
        .map((field) => field.value ?? ""),
    ].filter(Boolean);
    const built = await this.wasm
      .newApiCredential({
        name,
        login: {
          username: request.login.username ?? null,
          password: request.login.password ?? null,
          totp: request.login.totp ?? null,
          uris: (request.login.uris ?? []).map((entry) => ({
            uri: entry.uri ?? null,
            matchType: entry.matchType ?? null,
          })),
        },
        expiry: request.expiry ?? null,
        extraFields: (request.extraFields ?? []).map((field) => ({
          name: field.name ?? null,
          fieldType: fieldTypeToCode(field.fieldType),
          value: field.value ?? null,
          linkedId: field.linkedId ?? null,
        })),
      })
      .catch((err: unknown) => {
        throw mapWasmError(err, secrets);
      });
    return {
      ...fromWasmNewVaultItem(built.item),
      notes: request.notes ?? null,
      favorite: request.favorite ?? false,
      folderId: request.folderId ?? null,
    };
  }

  async createItem(newItem: NewVaultItem): Promise<VaultItem> {
    const trimmedName = newItem.name.trim();
    if (!trimmedName) {
      throw new VaultError("invalidRequest", "Item name cannot be empty");
    }
    const ctx = await this.ensureUnlocked();
    const wasmItem = toWasmNewVaultItem({ ...newItem, name: trimmedName });
    const encrypted = await this.wasm
      .encryptNewItem({
        state: ctx.state,
        item: wasmItem,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    if (!encrypted.cipherRequest.encryptedFor && ctx.account.userId) {
      encrypted.cipherRequest.encryptedFor = ctx.account.userId;
    }

    const createdWire = await this.withAccessToken(ctx, (http, token) =>
      http.createCipher(token, encrypted.cipherRequest),
    );

    const decrypted = await this.wasm
      .decryptSyncPayload({
        state: ctx.state,
        sync: { object: "sync", ciphers: [createdWire] },
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    const createdItem = decrypted.items[0] ? fromWasmVaultItem(decrypted.items[0]) : null;
    if (!createdItem) {
      throw new VaultError("internalError", "Failed to decrypt created cipher");
    }

    const nextCiphers = [...(ctx.syncPayload?.ciphers ?? []), createdWire];
    const nextSync: WireSyncResponse = {
      ...(ctx.syncPayload ?? { object: "sync" }),
      ciphers: nextCiphers,
    };
    ctx.syncPayload = nextSync;
    ctx.items = [...ctx.items, createdItem];
    await this.commitCache(ctx, nextSync);

    return createdItem;
  }

  async updateItem(update: UpdateVaultItem): Promise<VaultItem> {
    const trimmedId = update.id.trim();
    if (!trimmedId) {
      throw new VaultError("invalidRequest", "Item id is required");
    }
    const ctx = await this.ensureUnlocked();
    const existingItem = ctx.items.find(
      (entry) => entry.id === trimmedId && entry.deletedDate === null,
    );
    const existingWire: WireCipher | undefined = ctx.syncPayload?.ciphers?.find(
      (cipher) => cipher.id === trimmedId,
    );
    if (!existingItem || !existingWire) {
      throw new VaultError("notFound", "Vault item not found");
    }

    if (
      update.revisionDate !== undefined &&
      update.revisionDate !== existingWire.revisionDate
    ) {
      throw new VaultError(
        "conflict",
        "Cipher revision date does not match cached state; sync and retry",
      );
    }

    const merged = mergeUpdatedItem(existingItem, update);
    const encrypted = await this.wasm
      .encryptUpdateItem({
        state: ctx.state,
        existingCipher: existingWire,
        item: toWasmVaultItem(merged),
        nowUnixSecs: Math.floor(this.nowMs() / 1000),
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    if (!encrypted.cipherRequest.encryptedFor && ctx.account.userId) {
      encrypted.cipherRequest.encryptedFor = ctx.account.userId;
    }

    const updatedWire = await this.withAccessToken(ctx, (http, token) =>
      http.updateCipher(token, trimmedId, encrypted.cipherRequest),
    );

    const decrypted = await this.wasm
      .decryptSyncPayload({
        state: ctx.state,
        sync: { object: "sync", ciphers: [updatedWire] },
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    const updatedItem = decrypted.items[0] ? fromWasmVaultItem(decrypted.items[0]) : null;
    if (!updatedItem) {
      throw new VaultError("internalError", "Failed to decrypt updated cipher");
    }

    const nextCiphers = (ctx.syncPayload?.ciphers ?? []).map((cipher) =>
      cipher.id === trimmedId ? updatedWire : cipher,
    );
    const nextSync: WireSyncResponse = {
      ...(ctx.syncPayload ?? { object: "sync" }),
      ciphers: nextCiphers,
    };
    ctx.syncPayload = nextSync;
    ctx.items = ctx.items.map((item) => (item.id === trimmedId ? updatedItem : item));
    await this.commitCache(ctx, nextSync);

    return updatedItem;
  }

  async generatePassword(options: PasswordOptions = {}): Promise<{ password: string }> {
    return this.wasm.generatePassword(options).catch((err: unknown) => {
      throw mapWasmError(err);
    });
  }

  async generatePassphrase(options: PassphraseOptions = {}): Promise<{ passphrase: string }> {
    return this.wasm.generatePassphrase(options).catch((err: unknown) => {
      throw mapWasmError(err);
    });
  }

  async analyzeVault(): Promise<WatchtowerReport> {
    const ctx = await this.ensureUnlocked();
    const res = await this.wasm
      .analyzeVault({ items: ctx.items.map(toWasmVaultItem) })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });
    return res.report;
  }

  async listPasskeysForRp(
    params: PasskeyListParams,
    options: { includeReprompt?: boolean } = {},
  ): Promise<PasskeySummary[]> {
    const trimmedRpId = params.rpId.trim();
    if (!trimmedRpId) {
      throw new VaultError("invalidRequest", "rpId is required");
    }
    const ctx = await this.ensureUnlocked();
    const res = await this.wasm
      .listPasskeysForRp({
        items: ctx.items
          .filter((item) => options.includeReprompt === true || !requiresReprompt(item))
          .map(toWasmVaultItem),
        rpId: trimmedRpId,
        allowCredentials: params.allowCredentialIds,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    return res.passkeys.map((entry) => ({
      itemId: entry.itemId,
      itemName: entry.itemName,
      username: entry.username ?? null,
      credentialId: entry.rawId,
      vaultCredentialId: entry.credential.credentialId ?? null,
      rpId: entry.credential.rpId ?? null,
      rpName: entry.credential.rpName ?? null,
      userName: entry.credential.userName ?? null,
      userDisplayName: entry.credential.userDisplayName ?? null,
      creationDate: entry.credential.creationDate ?? null,
      discoverable: entry.credential.discoverable?.toLowerCase() !== "false",
      credentialIndex: entry.credentialIndex,
    }));
  }

  async createPasskey(params: PasskeyCreateParams): Promise<PasskeyCreateResult> {
    const trimmedRpId = params.rpId.trim();
    if (!trimmedRpId) {
      throw new VaultError("invalidRequest", "rpId is required");
    }
    const ctx = await this.ensureUnlocked();

    const targetItemId = params.targetItemId?.trim() || null;
    let targetItem: VaultItem | undefined;
    let existingWire: WireCipher | undefined;
    if (targetItemId) {
      targetItem = ctx.items.find(
        (entry) => entry.id === targetItemId && entry.deletedDate === null,
      );
      existingWire = ctx.syncPayload?.ciphers?.find((cipher) => cipher.id === targetItemId);
      if (!targetItem || !existingWire) {
        throw new VaultError("notFound", "Target login item not found");
      }
      if (targetItem.cipherType !== "login") {
        throw new VaultError("invalidRequest", "Passkeys can only be attached to login items");
      }
    }

    const nowUnixSecs = Math.floor(this.nowMs() / 1000);
    const created = await this.wasm
      .createPasskey({
        rpId: trimmedRpId,
        rpName: params.rpName ?? undefined,
        userHandle: params.userHandle,
        userName: params.userName,
        userDisplayName: params.userDisplayName ?? undefined,
        challenge: params.challenge ?? undefined,
        origin: params.origin ?? undefined,
        crossOrigin: params.crossOrigin ?? false,
        clientDataJson: params.clientDataJson ?? undefined,
        clientDataHash: params.clientDataHash ?? undefined,
        pubKeyCredParams: params.pubKeyCredParams,
        discoverable: params.discoverable ?? true,
        userVerified: params.userVerified ?? false,
        nowIso8601: params.creationDate ?? undefined,
        nowUnixSecs: params.creationDate ? undefined : nowUnixSecs,
        items: ctx.items.map(toWasmVaultItem),
        excludeCredentials: params.excludeCredentialIds,
        itemName: params.itemName ?? undefined,
        targetItem: targetItem ? toWasmVaultItem(targetItem) : undefined,
        existingCipher: existingWire,
        state: ctx.state,
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    if (!created.cipherRequest) {
      throw new VaultError("internalError", "WASM createPasskey did not return cipher request");
    }

    if (!created.cipherRequest.encryptedFor && ctx.account.userId) {
      created.cipherRequest.encryptedFor = ctx.account.userId;
    }

    const persistedWire = targetItem
      ? await this.withAccessToken(ctx, (http, token) =>
          http.updateCipher(token, targetItem.id, created.cipherRequest!),
        )
      : await this.withAccessToken(ctx, (http, token) =>
          http.createCipher(token, created.cipherRequest!),
        );

    const decrypted = await this.wasm
      .decryptSyncPayload({
        state: ctx.state,
        sync: { object: "sync", ciphers: [persistedWire] },
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    const persistedItem = decrypted.items[0] ? fromWasmVaultItem(decrypted.items[0]) : null;
    if (!persistedItem) {
      throw new VaultError("internalError", "Failed to decrypt passkey cipher");
    }

    const nextCiphers = targetItem
      ? (ctx.syncPayload?.ciphers ?? []).map((cipher) =>
          cipher.id === targetItem.id ? persistedWire : cipher,
        )
      : [...(ctx.syncPayload?.ciphers ?? []), persistedWire];
    const nextSync: WireSyncResponse = {
      ...(ctx.syncPayload ?? { object: "sync" }),
      ciphers: nextCiphers,
    };
    ctx.syncPayload = nextSync;
    ctx.items = targetItem
      ? ctx.items.map((item) => (item.id === targetItem.id ? persistedItem : item))
      : [...ctx.items, persistedItem];
    await this.commitCache(ctx, nextSync);
    await this.recordUsage(persistedItem.id);

    return {
      itemId: persistedItem.id,
      itemName: persistedItem.name,
      id: created.id,
      rawId: created.rawId,
      clientDataJson: created.clientDataJson,
      authenticatorData: created.authenticatorData,
      attestationObject: created.attestationObject,
      publicKeySpki: created.publicKeySpki,
      algorithm: created.algorithm,
      transports: created.transports,
    };
  }

  async assertPasskey(params: PasskeyAssertParams): Promise<PasskeyAssertResult> {
    const trimmedRpId = params.rpId.trim();
    if (!trimmedRpId) {
      throw new VaultError("invalidRequest", "rpId is required");
    }
    const ctx = await this.ensureUnlocked();
    const wasmItems = ctx.items.map(toWasmVaultItem);

    let candidateItemId = params.itemId?.trim() || null;
    if (!candidateItemId) {
      const listed = await this.wasm
        .listPasskeysForRp({
          items: wasmItems,
          rpId: trimmedRpId,
          allowCredentials: params.credentialId ? [params.credentialId] : undefined,
        })
        .catch((err: unknown) => {
          throw mapWasmError(err);
        });
      if (listed.passkeys.length === 1) {
        candidateItemId = listed.passkeys[0]!.itemId;
      }
    }

    const matchedItem = candidateItemId
      ? ctx.items.find((entry) => entry.id === candidateItemId && entry.deletedDate === null)
      : undefined;
    const existingWire = matchedItem
      ? ctx.syncPayload?.ciphers?.find((cipher) => cipher.id === matchedItem.id)
      : undefined;

    const asserted = await this.wasm
      .assertPasskey({
        items: wasmItems,
        itemId: params.itemId ?? candidateItemId ?? undefined,
        credentialId: params.credentialId ?? undefined,
        rpId: trimmedRpId,
        challenge: params.challenge ?? undefined,
        origin: params.origin ?? undefined,
        crossOrigin: params.crossOrigin ?? false,
        clientDataJson: params.clientDataJson ?? undefined,
        clientDataHash: params.clientDataHash ?? undefined,
        userVerified: params.userVerified ?? false,
        existingCipher: existingWire,
        state: ctx.state,
        nowUnixSecs: Math.floor(this.nowMs() / 1000),
      })
      .catch((err: unknown) => {
        throw mapWasmError(err);
      });

    let resolvedItemId = matchedItem?.id ?? "";
    let resolvedItemName = matchedItem?.name ?? "";

    if (asserted.counterUpdated && asserted.cipherRequest && existingWire) {
      if (!asserted.cipherRequest.encryptedFor && ctx.account.userId) {
        asserted.cipherRequest.encryptedFor = ctx.account.userId;
      }
      const updatedWire = await this.withAccessToken(ctx, (http, token) =>
        http.updateCipher(token, existingWire.id, asserted.cipherRequest!),
      );
      const decrypted = await this.wasm
        .decryptSyncPayload({
          state: ctx.state,
          sync: { object: "sync", ciphers: [updatedWire] },
        })
        .catch((err: unknown) => {
          throw mapWasmError(err);
        });
      const persistedItem = decrypted.items[0] ? fromWasmVaultItem(decrypted.items[0]) : null;
      if (!persistedItem) {
        throw new VaultError("internalError", "Failed to decrypt updated passkey cipher");
      }
      const nextCiphers = (ctx.syncPayload?.ciphers ?? []).map((cipher) =>
        cipher.id === existingWire.id ? updatedWire : cipher,
      );
      const nextSync: WireSyncResponse = {
        ...(ctx.syncPayload ?? { object: "sync" }),
        ciphers: nextCiphers,
      };
      ctx.syncPayload = nextSync;
      ctx.items = ctx.items.map((item) => (item.id === existingWire.id ? persistedItem : item));
      await this.commitCache(ctx, nextSync);
      resolvedItemId = persistedItem.id;
      resolvedItemName = persistedItem.name;
    }

    if (resolvedItemId) {
      await this.recordUsage(resolvedItemId);
    }

    return {
      itemId: resolvedItemId,
      itemName: resolvedItemName,
      id: asserted.id,
      rawId: asserted.rawId,
      clientDataJson: asserted.clientDataJson,
      authenticatorData: asserted.authenticatorData,
      signature: asserted.signature,
      userHandle: asserted.userHandle ?? null,
      counterUpdated: asserted.counterUpdated,
    };
  }
}
