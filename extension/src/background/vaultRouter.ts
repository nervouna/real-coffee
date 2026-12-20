import {
  NativeClient,
  toVaultStatus,
  type NativeVaultStatusRaw,
  type PasskeyReprompt,
} from "../bridge/nativeClient.ts";
import type {
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponse,
  RuntimeResponseFor,
} from "../shared/messages.ts";
import { safeErrorMessage } from "../shared/redact.ts";
import {
  VaultError,
  isRepromptSummary,
  requiresReprompt,
  type ActiveVaultTransport,
  type ExtensionSettings,
  type NewApiCredential,
  type NewVaultItem,
  type PasskeyAssertParams,
  type PasskeyAssertResult,
  type PasskeyCreateParams,
  type PasskeyCreateResult,
  type PasskeyListParams,
  type PasskeySummary,
  type ReleasedVaultItem,
  type SignInResult,
  type SyncResult,
  type TotpCode,
  type UpdateVaultItem,
  type UriMatchMode,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
} from "../shared/types.ts";
import { StandaloneVault } from "../vault/standaloneVault.ts";
import { SettingsStore } from "../vault/storage.ts";
import { WasmClient, fromWasmVaultItem } from "../wasm/client.ts";
import { validatedRpIdForOrigin } from "../shared/webauthn.ts";
import { dispatchQuickFill, pushQuickFill, selectQuickFillFrames } from "./quickFill.ts";
import {
  getFrameDocumentId,
  getTabFrames,
  selectMatchingFrameIds,
  type TabFrame,
} from "../shared/frames.ts";
import {
  CLIPBOARD_CLEAR_ALARM,
  ClipboardService,
  type AlarmsLike,
  type ClipboardFrameTarget,
} from "./clipboard.ts";
import { InlineCards } from "./inlineCards.ts";
import { RepromptVerificationGate, type RepromptWindowOpener } from "./repromptVerification.ts";
import {
  CONTENT_ALLOWED_TYPES,
  REPROMPT_PAGE_ALLOWED_TYPES,
  assertSameOrigin,
  classifySender,
  defaultRuntimeIdentity,
  parseWebUrl,
  sanitizeSettings,
  sanitizeStatus,
  toFillItem,
  type Caller,
  type ContentCaller,
  type RuntimeIdentity,
  type SenderLike,
} from "./senderPolicy.ts";

export const IDLE_LOCK_ALARM = "rc.idle-lock";

export interface VaultRouterOptions {
  nativeClient: NativeClient;
  standaloneVault: StandaloneVault;
  wasmClient: WasmClient;
  settingsStore?: SettingsStore;
  alarms?: AlarmsLike;
  clipboard?: ClipboardService;
  runtimeIdentity?: RuntimeIdentity;
  getFrames?: (tabId: number) => Promise<TabFrame[]>;
  currentDocumentId?: (tabId: number, frameId: number) => Promise<string | null>;
  getActiveTabId?: () => Promise<number | undefined>;
  sendToFrame?: (
    tabId: number,
    message: ContentScriptPushMessage,
    frameId: number,
  ) => Promise<unknown>;
  now?: () => number;
  repromptOpener?: RepromptWindowOpener;
}

export const QUICK_FILL_TOKEN_TTL_MS = 60_000;
export const PENDING_CAPTURE_TTL_MS = 120_000;

interface StoredCapture {
  frameId: number;
  origin: string;
  title: string;
  username: string;
  password: string;
  expiresAt: number;
}

interface ResolvedRoute {
  transport: ActiveVaultTransport;
  nativeAvailable: boolean;
  nativeStatus?: NativeVaultStatusRaw;
}

function withoutRepromptFlags<T extends PasskeyCreateParams | PasskeyAssertParams>(params: T): T {
  const copy: Record<string, unknown> = { ...(params as PasskeyCreateParams | PasskeyAssertParams) };
  delete copy.biometricReprompt;
  delete copy.includeReprompt;
  return copy as unknown as T;
}

function defaultAlarms(): AlarmsLike | undefined {
  if (typeof chrome !== "undefined" && chrome.alarms) {
    return chrome.alarms as unknown as AlarmsLike;
  }
  return undefined;
}

function optionalMasterPassword(value: unknown): string | undefined {
  if (value === undefined) {
    return undefined;
  }
  if (typeof value !== "string") {
    throw new VaultError("invalidRequest", "masterPassword must be a string");
  }
  return value;
}

async function defaultActiveTabId(): Promise<number | undefined> {
  if (typeof chrome === "undefined" || !chrome.tabs?.query) {
    return undefined;
  }
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    return tabs[0]?.id;
  } catch {
    return undefined;
  }
}

async function defaultSendToFrame(
  tabId: number,
  message: ContentScriptPushMessage,
  frameId: number,
): Promise<unknown> {
  return chrome.tabs.sendMessage(tabId, message, { frameId });
}

interface NativeRepromptItem {
  itemId: string;
  itemName: string;
}

export class VaultRouter {
  private readonly nativeClient: NativeClient;
  private readonly standaloneVault: StandaloneVault;
  private readonly wasmClient: WasmClient;
  private readonly settingsStore: SettingsStore;
  private readonly alarms: AlarmsLike | undefined;
  private readonly clipboard: ClipboardService;
  private readonly runtimeIdentity: RuntimeIdentity | undefined;
  private readonly getFrames: (tabId: number) => Promise<TabFrame[]>;
  private readonly currentDocumentId: (tabId: number, frameId: number) => Promise<string | null>;
  private readonly getActiveTabId: () => Promise<number | undefined>;
  private readonly now: () => number;
  private readonly pendingQuickFill = new Map<number, number>();
  private readonly pendingCaptures = new Map<number, StoredCapture>();
  private readonly inlineCards: InlineCards;
  private cardSession: string | null = null;
  private lastRouteTransport: ActiveVaultTransport | null = null;
  private standaloneHandedToDesktop = false;
  readonly repromptGate: RepromptVerificationGate | null;
  private readonly sendToFrame: (
    tabId: number,
    message: ContentScriptPushMessage,
    frameId: number,
  ) => Promise<unknown>;

  constructor(options: VaultRouterOptions) {
    this.nativeClient = options.nativeClient;
    this.standaloneVault = options.standaloneVault;
    this.wasmClient = options.wasmClient;
    this.settingsStore = options.settingsStore ?? new SettingsStore();
    this.alarms = options.alarms ?? defaultAlarms();
    this.clipboard =
      options.clipboard ??
      new ClipboardService({
        alarms: this.alarms,
        settingsStore: this.settingsStore,
      });
    this.runtimeIdentity = options.runtimeIdentity ?? defaultRuntimeIdentity();
    this.getFrames = options.getFrames ?? getTabFrames;
    this.currentDocumentId = options.currentDocumentId ?? getFrameDocumentId;
    this.getActiveTabId = options.getActiveTabId ?? defaultActiveTabId;
    this.sendToFrame = options.sendToFrame ?? defaultSendToFrame;
    this.now = options.now ?? Date.now;
    this.repromptGate = options.repromptOpener
      ? new RepromptVerificationGate({
          opener: options.repromptOpener,
          verify: (masterPassword) => this.standaloneVault.verifyMasterPassword(masterPassword),
        })
      : null;
    this.inlineCards = new InlineCards({
      status: () => this.cardStatus(),
      search: () => this.searchItems("", undefined, false),
      read: async (id, recordUsage) => {
        const native = recordUsage ? this.nativeClient.withUserActivity() : this.nativeClient;
        const item = await this.getItem(id, { recordUsage }, native);
        if (recordUsage) {
          await this.scheduleIdleLockIfEnabled();
        }
        return item;
      },
    });
    this.nativeClient.onHostEvent(() => {
      if (this.lastRouteTransport === "native") {
        this.invalidateCardSession();
        this.pendingCaptures.clear();
      }
    });
  }

  private invalidateCardSession(): void {
    this.cardSession = null;
    this.inlineCards.cancel();
  }

  private async cardStatus(native = this.nativeClient): Promise<VaultStatus & { cardSession?: string }> {
    this.cardSession ??= crypto.randomUUID();
    const cardSession = this.cardSession;
    const status = await this.getStatus(native);
    if (status.status !== "unlocked" || this.cardSession !== cardSession) {
      return status;
    }
    return { ...status, cardSession };
  }

  private routed(route: ResolvedRoute): ResolvedRoute {
    if (this.lastRouteTransport !== null && this.lastRouteTransport !== route.transport) {
      this.invalidateCardSession();
    }
    this.lastRouteTransport = route.transport;
    return route;
  }

  private async resolveRoute(native: NativeClient = this.nativeClient): Promise<ResolvedRoute> {
    const settings = await this.settingsStore.load();
    if (settings.transportPreference === "wasm") {
      return this.routed({ transport: "wasm", nativeAvailable: false });
    }
    if (settings.transportPreference === "native") {
      return this.routed({ transport: "native", nativeAvailable: true });
    }

    try {
      const nativeStatus = await native.ping();
      if (nativeStatus.status === "signedOut") {
        const standaloneStatus = await this.standaloneVault.getStatus(true);
        if (standaloneStatus.status !== "signedOut") {
          return this.routed({ transport: "wasm", nativeAvailable: true, nativeStatus });
        }
      }
      return this.routed({ transport: "native", nativeAvailable: true, nativeStatus });
    } catch (error) {
      if (error instanceof VaultError && error.code === "nativeUnavailable") {
        return this.routed({ transport: "wasm", nativeAvailable: false });
      }
      throw error;
    }
  }

  private async syncAfterUnlock(): Promise<void> {
    try {
      await this.standaloneVault.sync();
    } catch {
      return;
    }
  }

  private async scheduleIdleLockIfEnabled(): Promise<void> {
    if (!this.alarms) {
      return;
    }
    const settings = await this.settingsStore.load();
    if (await this.followsDesktopIdleLock(settings.transportPreference)) {
      if (!this.standaloneHandedToDesktop) {
        await this.lockStandaloneVault();
        this.standaloneHandedToDesktop = true;
      }
      await this.alarms.clear(IDLE_LOCK_ALARM);
      return;
    }
    this.standaloneHandedToDesktop = false;
    if (settings.lockTimeoutMinutes > 0) {
      await this.alarms.create(IDLE_LOCK_ALARM, {
        delayInMinutes: settings.lockTimeoutMinutes,
      });
    } else {
      await this.alarms.clear(IDLE_LOCK_ALARM);
    }
  }

  private async lockStandaloneVault(): Promise<void> {
    try {
      await this.standaloneVault.lock();
    } catch (error) {
      if (!(error instanceof VaultError && error.code === "notSignedIn")) {
        throw error;
      }
    }
  }

  private async followsDesktopIdleLock(
    preference: ExtensionSettings["transportPreference"],
  ): Promise<boolean> {
    if (preference === "wasm") {
      return false;
    }
    if (preference === "native") {
      return true;
    }
    if (this.lastRouteTransport !== null) {
      return this.lastRouteTransport === "native";
    }
    try {
      return (await this.resolveRoute()).transport === "native";
    } catch {
      return false;
    }
  }

  async getStatus(native: NativeClient = this.nativeClient): Promise<VaultStatus> {
    const settings = await this.settingsStore.load();
    if (settings.transportPreference === "wasm") {
      this.routed({ transport: "wasm", nativeAvailable: false });
      const nativeAvailable = await native.isAvailable({ keepConnection: false });
      return this.standaloneVault.getStatus(nativeAvailable);
    }
    if (settings.transportPreference === "native") {
      this.routed({ transport: "native", nativeAvailable: true });
      const raw = await native.getStatus();
      return toVaultStatus(raw, "native", true);
    }

    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      const raw = route.nativeStatus ?? (await native.getStatus());
      return toVaultStatus(raw, "native", true);
    }
    return this.standaloneVault.getStatus(route.nativeAvailable);
  }

  private async captureAllowedFor(caller: ContentCaller, native: NativeClient): Promise<boolean> {
    let status: VaultStatus;
    try {
      status = await this.getStatus(native);
    } catch {
      return false;
    }
    if (status.baseUrl === null) {
      return status.status === "signedOut";
    }
    const server = parseWebUrl(status.baseUrl);
    return server !== null && server.origin !== caller.origin;
  }

  async getSettings(): Promise<ExtensionSettings> {
    return this.settingsStore.load();
  }

  async updateSettings(patch: Partial<ExtensionSettings>): Promise<ExtensionSettings> {
    const next = await this.settingsStore.save(patch);
    if (!next.showInlineMenu) {
      this.inlineCards.cancel();
    }
    if (patch.transportPreference !== undefined) {
      this.invalidateCardSession();
      this.lastRouteTransport = null;
    }
    await this.scheduleIdleLockIfEnabled();
    return next;
  }

  async signIn(
    baseUrl: string,
    email: string,
    masterPassword: string,
    twoFactor?: { provider: number; token: string; remember?: boolean },
    native: NativeClient = this.nativeClient,
  ): Promise<SignInResult> {
    const settings = await this.settingsStore.load();
    if (settings.transportPreference === "native") {
      throw new VaultError(
        "unsupported",
        "Native bridge uses your Real Coffee macOS app account; switch transport to standalone to sign in here",
      );
    }
    if (settings.transportPreference === "auto") {
      try {
        const nativeStatus = await native.ping();
        if (nativeStatus.status !== "signedOut") {
          throw new VaultError(
            "unsupported",
            "Native macOS bridge is already signed in; switch transport to standalone to sign in separately",
          );
        }
      } catch (error) {
        if (!(error instanceof VaultError && error.code === "nativeUnavailable")) {
          throw error;
        }
      }
    }

    this.invalidateCardSession();
    const result = await this.standaloneVault.signIn({
      baseUrl,
      email,
      masterPassword,
      twoFactor,
    });
    if (result.status === "unlocked") {
      this.lastRouteTransport = null;
      await this.syncAfterUnlock();
      await this.scheduleIdleLockIfEnabled();
    }
    return result;
  }

  async signOut(native: NativeClient = this.nativeClient): Promise<VaultStatus> {
    this.invalidateCardSession();
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      throw new VaultError(
        "unsupported",
        "Sign out from the Real Coffee macOS app when using native bridge",
      );
    }
    this.repromptGate?.locked();
    await this.alarms?.clear(IDLE_LOCK_ALARM);
    this.pendingCaptures.clear();
    return this.standaloneVault.signOut();
  }

  async unlockWithPassword(
    masterPassword: string,
    native: NativeClient = this.nativeClient,
  ): Promise<VaultStatus> {
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      const raw = await native.unlockWithPassword(masterPassword);
      this.invalidateCardSession();
      await this.scheduleIdleLockIfEnabled();
      return toVaultStatus(raw, "native", true);
    }
    const status = await this.standaloneVault.unlockWithPassword(masterPassword);
    this.invalidateCardSession();
    await this.syncAfterUnlock();
    await this.scheduleIdleLockIfEnabled();
    return status;
  }

  async unlockWithBiometrics(
    reason?: string,
    native: NativeClient = this.nativeClient,
  ): Promise<VaultStatus> {
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      const raw = await native.unlockWithBiometrics(reason);
      this.invalidateCardSession();
      await this.scheduleIdleLockIfEnabled();
      return toVaultStatus(raw, "native", true);
    }
    throw new VaultError(
      "biometricsUnavailable",
      "Biometric unlock requires the Real Coffee macOS desktop bridge",
    );
  }

  async lock(native: NativeClient = this.nativeClient): Promise<VaultStatus> {
    this.invalidateCardSession();
    this.repromptGate?.locked();
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      await this.lockStandaloneVault();
    }
    await this.alarms?.clear(IDLE_LOCK_ALARM);
    this.pendingCaptures.clear();
    if (route.transport === "native") {
      const raw = await native.lock();
      return toVaultStatus(raw, "native", true);
    }
    return this.standaloneVault.lock();
  }

  async sync(native: NativeClient = this.nativeClient): Promise<SyncResult> {
    const route = await this.resolveRoute(native);
    const res =
      route.transport === "native"
        ? await native.sync()
        : await this.standaloneVault.sync();
    return res;
  }

  async listItemsForUri(
    uri: string,
    matchMode?: UriMatchMode,
    native: NativeClient = this.nativeClient,
  ): Promise<VaultItemSummary[]> {
    const route = await this.resolveRoute(native);
    return this.listItemsForUriOnRoute(route, uri, matchMode, native);
  }

  private async listItemsForUriOnRoute(
    route: ResolvedRoute,
    uri: string,
    matchMode: UriMatchMode | undefined,
    native: NativeClient,
  ): Promise<VaultItemSummary[]> {
    const effectiveMode = matchMode ?? (await this.settingsStore.load()).defaultUriMatchMode;
    return route.transport === "native"
      ? native.listItemsForUri(uri, effectiveMode)
      : this.standaloneVault.listItemsForUri(uri, effectiveMode);
  }

  async listPasskeyTargets(
    uri: string,
    native: NativeClient = this.nativeClient,
  ): Promise<VaultItemSummary[]> {
    const route = await this.resolveRoute(native);
    const items = await this.listItemsForUriOnRoute(route, uri, undefined, native);
    return items
      .filter(
        (item) =>
          item.cipherType === "login" &&
          item.domainMatched === true &&
          item.isApiCredential !== true &&
          (route.transport === "native" || this.repromptGate !== null || !requiresReprompt(item)),
      )
      .map(({ subtitle: _subtitle, ...rest }) => rest as VaultItemSummary);
  }

  async searchItems(
    query: string,
    contextUri?: string,
    includeDeleted = false,
    native: NativeClient = this.nativeClient,
  ): Promise<VaultItemSummary[]> {
    const route = await this.resolveRoute(native);
    const items =
      route.transport === "native"
        ? await native.searchItems(query, contextUri, includeDeleted)
        : await this.standaloneVault.searchItems(query, contextUri, includeDeleted);
    return items;
  }

  async getItem(
    id: string,
    options: { recordUsage?: boolean; includeDeleted?: boolean; masterPassword?: string } = {},
    native: NativeClient = this.nativeClient,
  ): Promise<ReleasedVaultItem> {
    const { masterPassword, ...readOptions } = options;
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      return masterPassword === undefined
        ? native.getItem(id, readOptions)
        : native.getItemWithMasterPassword(id, masterPassword, readOptions);
    }
    if (masterPassword !== undefined) {
      await this.standaloneVault.verifyMasterPassword(masterPassword);
    }
    return this.standaloneVault.getItem(id, readOptions);
  }

  async generateTotp(
    params: {
      itemId?: string;
      secret?: string;
      timestampSecs?: number;
      masterPassword?: string;
    },
    native: NativeClient = this.nativeClient,
  ): Promise<TotpCode> {
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      return native.generateTotp(params);
    }
    const { masterPassword, ...totpParams } = params;
    if (masterPassword !== undefined) {
      await this.standaloneVault.verifyMasterPassword(masterPassword);
    }
    return this.standaloneVault.generateTotp(totpParams);
  }

  async createItem(
    item: NewVaultItem,
    native: NativeClient = this.nativeClient,
  ): Promise<ReleasedVaultItem> {
    const route = await this.resolveRoute(native);
    const created =
      route.transport === "native"
        ? await native.createItem(item)
        : await this.standaloneVault.createItem(item);
    return created;
  }

  async createApiCredential(
    request: NewApiCredential,
    native: NativeClient = this.nativeClient,
  ): Promise<ReleasedVaultItem> {
    const built = await this.standaloneVault.buildApiCredential(request);
    return this.createItem(built, native);
  }

  async updateItem(
    item: UpdateVaultItem,
    native: NativeClient = this.nativeClient,
    masterPassword?: string,
  ): Promise<ReleasedVaultItem> {
    const route = await this.resolveRoute(native);
    if (route.transport === "native") {
      return native.updateItem(item, masterPassword);
    }
    if (masterPassword !== undefined) {
      await this.standaloneVault.verifyMasterPassword(masterPassword);
    }
    return this.standaloneVault.updateItem(item);
  }

  async listPasskeysForRp(
    params: PasskeyListParams,
    native: NativeClient = this.nativeClient,
  ): Promise<PasskeySummary[]> {
    const route = await this.resolveRoute(native);
    return this.listPasskeysOnRoute(route, params, native);
  }

  private listPasskeysOnRoute(
    route: ResolvedRoute,
    params: PasskeyListParams,
    native: NativeClient,
  ): Promise<PasskeySummary[]> {
    const request = { rpId: params.rpId, allowCredentialIds: params.allowCredentialIds };
    return route.transport === "native"
      ? native.listPasskeysForRp(request)
      : this.standaloneVault.listPasskeysForRp(request, { includeReprompt: this.repromptGate !== null });
  }

  private async nativeRepromptItem(
    route: ResolvedRoute,
    itemId: string,
    native: NativeClient,
    caller: ContentCaller | undefined,
  ): Promise<NativeRepromptItem | null> {
    if (route.transport === "native") {
      const item = await native.getItem(itemId);
      return requiresReprompt(item) ? { itemId, itemName: item.name } : null;
    }
    const item = await this.standaloneVault.getItem(itemId);
    if (requiresReprompt(item)) {
      if (!caller || !this.repromptGate) {
        throw new VaultError(
          "repromptRequired",
          "Passkeys on items that require the master password are not available in the browser",
        );
      }
      await this.assertCallerDocument(caller);
      await this.repromptGate.request({
        tabId: caller.tabId,
        frameId: caller.frameId,
        itemId,
        origin: caller.origin,
        itemName: item.name,
      });
      await this.assertCallerDocument(caller);
    }
    return null;
  }

  private async sendNativePasskey<T>(
    send: (reprompt?: PasskeyReprompt) => Promise<T>,
    guarded: NativeRepromptItem | null,
    native: NativeClient,
    caller: ContentCaller | undefined,
  ): Promise<T> {
    if (guarded === null) {
      return send();
    }
    const gate = this.repromptGate;
    let hostLocked = false;
    const stopWatching = native.onHostEvent(() => {
      hostLocked = true;
      gate?.locked();
    });
    try {
      try {
        return await send({ biometric: true });
      } catch (error) {
        if (!(error instanceof VaultError && error.code === "biometricsUnavailable") || !caller || !gate) {
          throw error;
        }
      }
      await this.assertCallerDocument(caller);
      this.assertHostStillUnlocked(hostLocked);
      const masterPassword = await gate.request(
        {
          tabId: caller.tabId,
          frameId: caller.frameId,
          itemId: guarded.itemId,
          origin: caller.origin,
          itemName: guarded.itemName,
        },
        (candidate) => native.verifyMasterPassword(candidate).then(() => undefined),
      );
      await this.assertCallerDocument(caller);
      this.assertHostStillUnlocked(hostLocked);
      return await send({ masterPassword });
    } finally {
      stopWatching();
    }
  }

  private assertHostStillUnlocked(hostLocked: boolean): void {
    if (hostLocked) {
      throw new VaultError("repromptRequired", "The desktop vault locked during the master password check");
    }
  }

  private async assertCallerDocument(caller: ContentCaller): Promise<void> {
    const expected = caller.documentId;
    let current: string | null = null;
    if (typeof expected === "string" && expected.length > 0) {
      try {
        current = await this.currentDocumentId(caller.tabId, caller.frameId);
      } catch {
        current = null;
      }
    }
    if (current === null || current !== expected) {
      throw new VaultError(
        "repromptRequired",
        "The page that asked for this passkey could not be confirmed",
      );
    }
  }

  private async resolvePasskeyItem(
    route: ResolvedRoute,
    params: PasskeyAssertParams,
    native: NativeClient,
  ): Promise<string> {
    if (typeof params.itemId === "string" && params.itemId.length > 0) {
      return params.itemId;
    }
    if (typeof params.credentialId !== "string" || params.credentialId.length === 0) {
      throw new VaultError("invalidRequest", "itemId or credentialId is required");
    }
    const entries = await this.listPasskeysOnRoute(
      route,
      { rpId: params.rpId, allowCredentialIds: [params.credentialId] },
      native,
    );
    const itemIds = [...new Set(entries.map((entry) => entry.itemId))];
    const [itemId] = itemIds;
    if (itemId === undefined) {
      throw new VaultError("notFound", "Matching passkey not found");
    }
    if (itemIds.length > 1) {
      throw new VaultError("invalidRequest", "itemId is required when several items hold the credential");
    }
    return itemId;
  }

  async createPasskey(
    params: PasskeyCreateParams,
    native: NativeClient = this.nativeClient,
    caller?: ContentCaller,
  ): Promise<PasskeyCreateResult> {
    const request = withoutRepromptFlags(params);
    const route = await this.resolveRoute(native);
    const targetItemId =
      typeof request.targetItemId === "string" ? request.targetItemId.trim() : "";
    const guarded =
      targetItemId.length > 0 ? await this.nativeRepromptItem(route, targetItemId, native, caller) : null;
    return route.transport === "native"
      ? this.sendNativePasskey((reprompt) => native.createPasskey(request, reprompt), guarded, native, caller)
      : this.standaloneVault.createPasskey(request);
  }

  async assertPasskey(
    params: PasskeyAssertParams,
    native: NativeClient = this.nativeClient,
    caller?: ContentCaller,
  ): Promise<PasskeyAssertResult> {
    const request = withoutRepromptFlags(params);
    const route = await this.resolveRoute(native);
    const itemId = await this.resolvePasskeyItem(route, request, native);
    const guarded = await this.nativeRepromptItem(route, itemId, native, caller);
    const pinned = { ...request, itemId };
    return route.transport === "native"
      ? this.sendNativePasskey((reprompt) => native.assertPasskey(pinned, reprompt), guarded, native, caller)
      : this.standaloneVault.assertPasskey(pinned);
  }

  async handleAlarm(alarmName: string): Promise<void> {
    if (alarmName === IDLE_LOCK_ALARM) {
      this.invalidateCardSession();
      this.repromptGate?.locked();
      this.pendingCaptures.clear();
      await this.lockConnectedNativeHost();
      await this.lockStandaloneVault();
      return;
    }
    if (alarmName === CLIPBOARD_CLEAR_ALARM) {
      await this.clipboard.clear();
    }
  }

  private async lockConnectedNativeHost(): Promise<void> {
    if (!this.nativeClient.isConnected()) {
      return;
    }
    const settings = await this.settingsStore.load();
    if (settings.transportPreference === "wasm") {
      return;
    }
    if (await this.followsDesktopIdleLock(settings.transportPreference)) {
      return;
    }
    try {
      await this.nativeClient.lock();
    } catch (error) {
      if (!(error instanceof VaultError)) {
        throw error;
      }
    }
  }

  async startQuickFill(tabId: number): Promise<number[]> {
    this.inlineCards.cancel();
    const matched = await selectQuickFillFrames(tabId, {
      getFrames: this.getFrames,
      hasMatch: (url) => this.hasMatchingLogin(url),
    });
    if (matched.length > 0) {
      this.pendingQuickFill.delete(tabId);
    } else {
      this.pendingQuickFill.set(tabId, this.now() + QUICK_FILL_TOKEN_TTL_MS);
    }
    const frameIds = matched.length > 0 ? matched : [0];
    await pushQuickFill(tabId, frameIds, this.sendToFrame);
    return frameIds;
  }

  private consumeQuickFillToken(tabId: number): boolean {
    const expiry = this.pendingQuickFill.get(tabId);
    this.pendingQuickFill.delete(tabId);
    return expiry !== undefined && expiry > this.now();
  }

  async hasMatchingLogin(url: string, native: NativeClient = this.nativeClient): Promise<boolean> {
    const items = await this.listItemsForUri(url, undefined, native);
    return items.some(
      (item) =>
        item.cipherType === "login" && item.domainMatched === true && item.isApiCredential !== true,
    );
  }

  private async matchingFrameTarget(
    itemId: string,
    native: NativeClient,
  ): Promise<ClipboardFrameTarget | undefined> {
    const tabId = await this.getActiveTabId();
    if (tabId === undefined) {
      return undefined;
    }
    const frames = await this.getFrames(tabId);
    const frameIds = await selectMatchingFrameIds(frames, async (url) => {
      const items = await this.listItemsForUri(url, undefined, native);
      return items.some(
        (item) =>
          item.id === itemId && item.domainMatched === true && item.isApiCredential !== true,
      );
    });
    return frameIds.length > 0 ? { tabId, frameIds } : undefined;
  }

  private async requireMatchingItem(
    caller: ContentCaller,
    id: unknown,
    native: NativeClient,
  ): Promise<string> {
    if (typeof id !== "string" || !id) {
      throw new VaultError("invalidRequest", "id is required");
    }
    const items = await this.listItemsForUri(caller.url, undefined, native);
    const hit = items.find(
      (item) =>
        item.id === id &&
        item.cipherType === "login" &&
        item.domainMatched === true &&
        item.isApiCredential !== true,
    );
    if (!hit) {
      throw new VaultError("forbidden", "Item does not match the requesting frame");
    }
    if (requiresReprompt(hit)) {
      throw new VaultError(
        "repromptRequired",
        "This item requires your master password; fill it from the Real Coffee toolbar popup",
      );
    }
    return id;
  }

  private async buildFillItem(item: VaultItem, native: NativeClient): Promise<VaultItem> {
    const filled = { ...item };
    if (item.login?.totp && !item.totpCode) {
      try {
        filled.totpCode = await this.generateTotp({ itemId: item.id }, native);
      } catch {
        filled.totpCode = null;
      }
    }
    return toFillItem(filled);
  }

  private assertRpId(caller: ContentCaller, rpId: unknown): string {
    const normalized = typeof rpId === "string" ? validatedRpIdForOrigin(rpId, caller.origin) : null;
    if (!normalized) {
      throw new VaultError("forbidden", "rpId does not match the requesting frame");
    }
    return normalized;
  }

  private assertPasskeyOrigin(
    caller: ContentCaller,
    request: { origin?: string | null; clientDataJson?: string | null; clientDataHash?: string | null },
  ): void {
    if (request.clientDataJson != null || request.clientDataHash != null) {
      throw new VaultError("forbidden", "client data cannot be supplied by page frames");
    }
    const origin = request.origin;
    if (origin !== undefined && origin !== null && origin !== caller.origin) {
      throw new VaultError("forbidden", "origin does not match the requesting frame");
    }
  }

  private async dispatchContentMessage(
    message: RuntimeRequest,
    caller: ContentCaller,
    native: NativeClient,
  ): Promise<unknown> {
    if ("masterPassword" in message) {
      throw new VaultError("forbidden", "A master password cannot be supplied by page frames");
    }
    switch (message.type) {
      case "vault:inlineCards":
        if (!(await this.getSettings()).showInlineMenu) {
          return null;
        }
        return this.inlineCards.prepare(caller, message.anchor);
      case "vault:chooseInlineCard":
        if ("index" in message || typeof message.menu !== "string") {
          throw new VaultError("invalidRequest", "Expected a card chooser request");
        }
        return this.inlineCards.choose(caller, message.menu);
      case "vault:receiveInlineCard":
        return this.inlineCards.receive(caller, message.delivery, message.fields);
      case "vault:getStatus":
        return sanitizeStatus(await this.getStatus(native));
      case "vault:getSettings":
        return sanitizeSettings(await this.getSettings());
      case "vault:unlockWithBiometrics": {
        const current = await this.getStatus(native);
        if (current.status === "unlocked") {
          return sanitizeStatus(current);
        }
        return sanitizeStatus(
          await this.unlockWithBiometrics(
            typeof message.reason === "string" ? message.reason : undefined,
            native,
          ),
        );
      }
      case "vault:getCapturePolicy":
        return { allowed: await this.captureAllowedFor(caller, native) };
      case "vault:stashCapture": {
        const capture = message.capture;
        if (
          !capture ||
          typeof capture.password !== "string" ||
          capture.password.length === 0 ||
          typeof capture.username !== "string" ||
          typeof capture.title !== "string"
        ) {
          throw new VaultError("invalidRequest", "capture payload is required");
        }
        if (!(await this.captureAllowedFor(caller, native))) {
          throw new VaultError("forbidden", "Logins are not captured on this page");
        }
        this.pruneCaptures();
        this.pendingCaptures.set(caller.tabId, {
          frameId: caller.frameId,
          origin: caller.origin,
          title: capture.title,
          username: capture.username,
          password: capture.password,
          expiresAt: this.now() + PENDING_CAPTURE_TTL_MS,
        });
        return { stashed: true as const };
      }
      case "vault:takeCapture": {
        this.pruneCaptures();
        const entry = this.pendingCaptures.get(caller.tabId);
        if (!entry || entry.origin !== caller.origin || entry.frameId !== caller.frameId) {
          return { capture: null };
        }
        this.pendingCaptures.delete(caller.tabId);
        if (entry.expiresAt <= this.now() || !(await this.captureAllowedFor(caller, native))) {
          return { capture: null };
        }
        return {
          capture: {
            origin: entry.origin,
            title: entry.title,
            username: entry.username,
            password: entry.password,
          },
        };
      }
      case "vault:discardCapture":
        this.pendingCaptures.delete(caller.tabId);
        return { discarded: true as const };
      case "vault:listItemsForUri":
        assertSameOrigin(caller, message.uri, "uri");
        return {
          items: (await this.listItemsForUri(caller.url, undefined, native))
            .filter((item) => item.domainMatched === true && item.isApiCredential !== true)
            .map(({ subtitle: _subtitle, ...rest }) => rest as VaultItemSummary),
        };
      case "vault:listPasskeyTargets":
        assertSameOrigin(caller, message.uri, "uri");
        return { items: await this.listPasskeyTargets(caller.url, native) };
      case "vault:getItem": {
        const id = await this.requireMatchingItem(caller, message.id, native);
        const item = await this.getItem(id, { recordUsage: message.recordUsage === true }, native);
        if (!isRepromptSummary(item) && item.isApiCredential === true) {
          throw new VaultError("forbidden", "Item does not match the requesting frame");
        }
        if (isRepromptSummary(item) || requiresReprompt(item)) {
          throw new VaultError(
            "repromptRequired",
            "This item requires your master password; fill it from the Real Coffee toolbar popup",
          );
        }
        return { item: await this.buildFillItem(item, native) };
      }
      case "vault:generateTotp": {
        if (message.secret !== undefined) {
          throw new VaultError("forbidden", "TOTP secrets cannot be supplied by page frames");
        }
        const id = await this.requireMatchingItem(caller, message.itemId, native);
        return this.generateTotp({ itemId: id }, native);
      }
      case "vault:createItem": {
        const login = message.item?.login;
        if (
          !message.item ||
          typeof message.item.name !== "string" ||
          (message.item.cipherType ?? "login") !== "login" ||
          !login ||
          !Array.isArray(login.uris) ||
          login.uris.length === 0
        ) {
          throw new VaultError("invalidRequest", "login capture payload is required");
        }
        for (const entry of login.uris) {
          assertSameOrigin(caller, entry?.uri, "login uri");
        }
        const created = await this.createItem(
          {
            cipherType: "login",
            name: message.item.name,
            login: {
              username: login.username ?? null,
              password: login.password ?? null,
              uris: login.uris.map((entry) => ({ uri: entry.uri ?? null, matchType: null })),
            },
          },
          native,
        );
        if (isRepromptSummary(created)) {
          throw new VaultError("repromptRequired", "The saved item requires your master password");
        }
        return { item: toFillItem({ ...created, totpCode: null }) };
      }
      case "vault:updateItem": {
        const patch = message.item;
        if (!patch || typeof patch.id !== "string") {
          throw new VaultError("invalidRequest", "item id is required");
        }
        const id = await this.requireMatchingItem(caller, patch.id, native);
        const updated = await this.updateItem(
          {
            id,
            login: {
              username: patch.login?.username,
              password: patch.login?.password,
            },
          },
          native,
        );
        if (isRepromptSummary(updated)) {
          throw new VaultError("repromptRequired", "The saved item requires your master password");
        }
        return { item: toFillItem({ ...updated, totpCode: null }) };
      }
      case "vault:listPasskeysForRp": {
        const rpId = this.assertRpId(caller, message.rpId);
        return {
          passkeys: await this.listPasskeysForRp(
            {
              rpId,
              allowCredentialIds: message.allowCredentialIds,
            },
            native,
          ),
        };
      }
      case "vault:requestQuickFill": {
        if (caller.frameId !== 0) {
          throw new VaultError("forbidden", "Quick fill can only be requested by the top frame");
        }
        if (!this.consumeQuickFillToken(caller.tabId)) {
          throw new VaultError("forbidden", "No quick fill is pending for this tab");
        }
        const frameIds = await dispatchQuickFill(
          caller.tabId,
          {
            getFrames: this.getFrames,
            hasMatch: (url) => this.hasMatchingLogin(url, native),
            send: this.sendToFrame,
          },
          { fallbackToTopFrame: false },
        );
        return { frameIds };
      }
      case "vault:createPasskey": {
        if (!message.request) {
          throw new VaultError("invalidRequest", "passkey creation request is required");
        }
        const rpId = this.assertRpId(caller, message.request.rpId);
        this.assertPasskeyOrigin(caller, message.request);
        return this.createPasskey({ ...message.request, rpId, origin: caller.origin }, native, caller);
      }
      case "vault:assertPasskey": {
        if (!message.request) {
          throw new VaultError("invalidRequest", "passkey assertion request is required");
        }
        const rpId = this.assertRpId(caller, message.request.rpId);
        this.assertPasskeyOrigin(caller, message.request);
        return this.assertPasskey({ ...message.request, rpId, origin: caller.origin }, native, caller);
      }
      case "clipboard:copy":
        if (typeof message.text !== "string") {
          throw new VaultError("invalidRequest", "clipboard text is required");
        }
        return this.clipboard.copy(message.text, {
          isSensitive: true,
          target: { tabId: caller.tabId, frameIds: [caller.frameId] },
        });
      default:
        throw new VaultError("forbidden", "Message is not available to page frames");
    }
  }

  async handleRuntimeMessage<K extends RuntimeRequest["type"]>(
    rawMessage: Extract<RuntimeRequest, { type: K }>,
    sender: SenderLike,
  ): Promise<RuntimeResponseFor<K>>;
  async handleRuntimeMessage(rawMessage: unknown, sender: SenderLike): Promise<RuntimeResponse>;
  async handleRuntimeMessage(rawMessage: unknown, sender: SenderLike): Promise<RuntimeResponse> {
    if (!rawMessage || typeof rawMessage !== "object" || !("type" in rawMessage)) {
      return {
        ok: false,
        error: { code: "invalidRequest", message: "Invalid runtime message payload" },
      };
    }

    const message = rawMessage as RuntimeRequest;
    const caller: Caller | null = classifySender(sender, this.runtimeIdentity);
    if (!caller) {
      return {
        ok: false,
        error: { code: "forbidden", message: "Sender is not authorized" },
      };
    }
    if (caller.kind === "content" && !CONTENT_ALLOWED_TYPES.has(String(message.type))) {
      return {
        ok: false,
        error: { code: "forbidden", message: "Message is not available to page frames" },
      };
    }
    if (caller.kind === "repromptPage" && !REPROMPT_PAGE_ALLOWED_TYPES.has(String(message.type))) {
      return {
        ok: false,
        error: { code: "forbidden", message: "Message is not available to the reprompt page" },
      };
    }
    if (
      message.type === "vault:inlineCards" || message.type === "vault:chooseInlineCard" ||
      message.type === "vault:receiveInlineCard"
    ) {
      if (
        caller.kind !== "content" || !caller.documentId?.trim() || !Number.isSafeInteger(sender.frameId) ||
        caller.url !== sender.url || !Number.isSafeInteger(caller.tabId)
      ) {
        return { ok: false, error: { code: "forbidden", message: "Expected a payment document" } };
      }
    }
    if (message.type === "vault:getItem" && (message.userInitiated || message.recordUsage)) {
      this.inlineCards.cancel();
    }
    const extraSecrets: string[] = [];
    const addSecret = (value: unknown): void => {
      if (typeof value === "string" && value.length > 0) {
        extraSecrets.push(value);
      }
    };
    if ("masterPassword" in message) {
      addSecret(message.masterPassword);
    }
    if (message.type === "vault:signIn") {
      addSecret(message.twoFactor?.token);
    }
    if (message.type === "vault:stashCapture") {
      addSecret(message.capture?.password);
    }
    if (message.type === "vault:generateTotp") {
      addSecret(message.secret);
    }
    if (message.type === "clipboard:copy") {
      addSecret(message.text);
    }

    const activity = this.countsAsActivity(message, caller);
    const native = activity ? this.nativeClient.withUserActivity() : this.nativeClient;
    try {
      const result =
        caller.kind === "content"
          ? await this.dispatchContentMessage(message, caller, native)
          : caller.kind === "repromptPage"
            ? await this.dispatchRepromptPageMessage(message)
            : await this.dispatchMessage(message, native);
      if (activity) {
        await this.scheduleIdleLockIfEnabled();
      }
      return { ok: true, result };
    } catch (error) {
      if (error instanceof VaultError) {
        return { ok: false, error: error.toPayload() };
      }
      return {
        ok: false,
        error: {
          code: "internalError",
          message: safeErrorMessage(error, extraSecrets),
        },
      };
    }
  }

  private async dispatchRepromptPageMessage(message: RuntimeRequest): Promise<unknown> {
    if (!this.repromptGate) {
      throw new VaultError("forbidden", "No master password check is pending for this ceremony");
    }
    switch (message.type) {
      case "vault:submitRepromptVerification":
        if (typeof message.ceremonyId !== "string" || typeof message.masterPassword !== "string") {
          throw new VaultError("invalidRequest", "ceremonyId and masterPassword are required");
        }
        return this.repromptGate.submit(message.ceremonyId, message.masterPassword);
      case "vault:describeRepromptCeremony":
        if (typeof message.ceremonyId !== "string") {
          throw new VaultError("invalidRequest", "ceremonyId is required");
        }
        return this.repromptGate.describe(message.ceremonyId);
      default:
        throw new VaultError("forbidden", "Unsupported reprompt page message");
    }
  }

  private pruneCaptures(): void {
    const now = this.now();
    for (const [tabId, entry] of this.pendingCaptures) {
      if (entry.expiresAt <= now) {
        this.pendingCaptures.delete(tabId);
      }
    }
  }

  private countsAsActivity(message: RuntimeRequest, caller: Caller): boolean {
    if (caller.kind === "privileged") {
      return message.type !== "vault:lock" && message.type !== "vault:signOut";
    }
    if (caller.kind === "repromptPage") {
      return false;
    }
    return message.type === "vault:getItem" && message.userInitiated === true;
  }

  private async dispatchMessage(message: RuntimeRequest, native: NativeClient): Promise<unknown> {
    switch (message.type) {
      case "vault:getStatus": {
        if (!message.cardFill) {
          return this.getStatus(native);
        }
        this.inlineCards.cancel();
        return this.cardStatus(native);
      }
      case "vault:getSettings":
        return this.getSettings();
      case "vault:updateSettings":
        return this.updateSettings(message.settings);
      case "vault:signIn":
        if (
          typeof message.baseUrl !== "string" ||
          typeof message.email !== "string" ||
          typeof message.masterPassword !== "string"
        ) {
          throw new VaultError("invalidRequest", "baseUrl, email, and masterPassword are required");
        }
        return this.signIn(
          message.baseUrl,
          message.email,
          message.masterPassword,
          message.twoFactor,
          native,
        );
      case "vault:signOut":
        return this.signOut(native);
      case "vault:unlockWithPassword":
        if (typeof message.masterPassword !== "string") {
          throw new VaultError("invalidRequest", "masterPassword is required");
        }
        return this.unlockWithPassword(message.masterPassword, native);
      case "vault:unlockWithBiometrics":
        return this.unlockWithBiometrics(message.reason, native);
      case "vault:lock":
        return this.lock(native);
      case "vault:requestQuickFill":
        throw new VaultError("forbidden", "Quick fill can only be requested by a content frame");
      case "vault:listPasskeyTargets":
        throw new VaultError("forbidden", "Passkey targets can only be requested by a content frame");
      case "vault:sync":
        return this.sync(native);
      case "vault:listItemsForUri":
        if (typeof message.uri !== "string") {
          throw new VaultError("invalidRequest", "uri is required");
        }
        return { items: await this.listItemsForUri(message.uri, message.matchMode, native) };
      case "vault:searchItems":
        if (typeof message.query !== "string") {
          throw new VaultError("invalidRequest", "query is required");
        }
        return {
          items: await this.searchItems(
            message.query,
            message.contextUri,
            message.includeDeleted ?? false,
            native,
          ),
        };
      case "vault:getItem":
        if (typeof message.id !== "string") {
          throw new VaultError("invalidRequest", "id is required");
        }
        return {
          item: await this.getItem(
            message.id,
            {
              recordUsage: message.recordUsage,
              includeDeleted: message.includeDeleted,
              masterPassword: optionalMasterPassword(message.masterPassword),
            },
            native,
          ),
        };
      case "vault:listFolders": {
        const route = await this.resolveRoute(native);
        if (route.transport === "native") {
          throw new VaultError(
            "unsupported",
            "Folder listing is only supported in standalone mode",
          );
        }
        return { folders: await this.standaloneVault.listFolders() };
      }
      case "vault:generateTotp":
        return this.generateTotp(
          {
            itemId: message.itemId,
            secret: message.secret,
            timestampSecs: message.timestampSecs,
            masterPassword: optionalMasterPassword(message.masterPassword),
          },
          native,
        );
      case "vault:createItem":
        return { item: await this.createItem(message.item, native) };
      case "vault:createApiCredential":
        if (!message.item || typeof message.item.name !== "string" || !message.item.login) {
          throw new VaultError("invalidRequest", "API credential payload is required");
        }
        return { item: await this.createApiCredential(message.item, native) };
      case "vault:updateItem":
        return {
          item: await this.updateItem(
            message.item,
            native,
            optionalMasterPassword(message.masterPassword),
          ),
        };
      case "vault:generatePassword": {
        const route = await this.resolveRoute(native);
        return route.transport === "native"
          ? native.generatePassword(message.options)
          : this.standaloneVault.generatePassword(message.options);
      }
      case "vault:generatePassphrase": {
        const route = await this.resolveRoute(native);
        return route.transport === "native"
          ? native.generatePassphrase(message.options)
          : this.standaloneVault.generatePassphrase(message.options);
      }
      case "vault:analyzeVault": {
        const route = await this.resolveRoute(native);
        if (route.transport === "native") {
          throw new VaultError(
            "unsupported",
            "Watchtower analysis is only supported in standalone mode",
          );
        }
        return { report: await this.standaloneVault.analyzeVault() };
      }
      case "vault:listPasskeysForRp":
        if (typeof message.rpId !== "string" || !message.rpId.trim()) {
          throw new VaultError("invalidRequest", "rpId is required");
        }
        return {
          passkeys: await this.listPasskeysForRp(
            {
              rpId: message.rpId,
              allowCredentialIds: message.allowCredentialIds,
            },
            native,
          ),
        };
      case "vault:createPasskey":
        if (!message.request || typeof message.request.rpId !== "string") {
          throw new VaultError("invalidRequest", "passkey creation request is required");
        }
        return this.createPasskey(message.request, native);
      case "vault:assertPasskey":
        if (!message.request || typeof message.request.rpId !== "string") {
          throw new VaultError("invalidRequest", "passkey assertion request is required");
        }
        return this.assertPasskey(message.request, native);
      case "vault:touchActivity":
        return { ok: true as const };
      case "vault:verifyMasterPassword": {
        if (typeof message.masterPassword !== "string") {
          throw new VaultError("invalidRequest", "masterPassword is required");
        }
        const route = await this.resolveRoute(native);
        if (route.transport === "native") {
          return native.verifyMasterPassword(message.masterPassword);
        }
        await this.standaloneVault.verifyMasterPassword(message.masterPassword);
        return { verified: true as const };
      }
      case "vault:inlineCards":
      case "vault:chooseInlineCard":
      case "vault:receiveInlineCard":
        throw new VaultError("forbidden", "Inline card actions require a payment document");
      case "vault:getCapturePolicy":
      case "vault:stashCapture":
      case "vault:takeCapture":
      case "vault:discardCapture":
        throw new VaultError("forbidden", "Capture messages are only available to content frames");
      case "vault:submitRepromptVerification":
        throw new VaultError("forbidden", "Only the reprompt page can submit a master password check");
      case "vault:describeRepromptCeremony":
        throw new VaultError("forbidden", "Only the reprompt page can describe a master password check");
      case "clipboard:copy":
        if (typeof message.text !== "string") {
          throw new VaultError("invalidRequest", "clipboard text is required");
        }
        return this.clipboard.copy(message.text, {
          clearAfterSeconds: message.clearAfterSeconds,
          isSensitive: message.isSensitive,
          target:
            typeof message.itemId === "string"
              ? await this.matchingFrameTarget(message.itemId, native)
              : undefined,
        });
      case "clipboard:clear":
        return this.clipboard.clear();
      default: {
        const exhaustive: never = message;
        throw new VaultError(
          "invalidRequest",
          `Unsupported runtime message: ${String((exhaustive as { type?: unknown }).type)}`,
        );
      }
    }
  }
}
