import { selectMatchingFrameIds } from "../shared/frames.ts";
import type { RuntimeRequest, RuntimeResponse } from "../shared/messages.ts";
import { redactSecrets, safeErrorMessage } from "../shared/redact.ts";
import {
  DEFAULT_SETTINGS,
  isRepromptSummary,
  requiresReprompt,
  type ExtensionSettings,
  type PassphraseOptions,
  type PasswordOptions,
  type ReleasedVaultItem,
  type TotpCode,
  type VaultErrorPayload,
  type VaultItem,
  type VaultItemSummary,
} from "../shared/types.ts";
import { currentCardFrames, fillCardFrames, findCardPage, type CardPage } from "./cardFill.ts";
import { isWebUrl } from "./format.ts";
import { applyApiCredentialExpiry } from "./itemForm.ts";
import type {
  ItemFormDraft,
  ItemFormMode,
  PopupEnvironment,
  PopupNotice,
  PopupState,
  PopupTab,
  SaveVaultItemInput,
  TotpEntryState,
  VaultTypeFilter,
} from "./types.ts";

export type PopupStateListener = (state: PopupState) => void;

type RepromptRun = (masterPassword: string | null) => Promise<void>;

interface PendingReprompt {
  run: RepromptRun;
  carriesPassword: boolean;
}

interface RepromptSubject {
  id: string;
  name: string;
  reprompt: number | null;
  requiresReprompt?: boolean;
}

const DEFAULT_PASSWORD_OPTIONS: Required<PasswordOptions> = {
  length: 20,
  uppercase: { enabled: true },
  lowercase: { enabled: true },
  digits: { enabled: true },
  symbols: { enabled: true },
  excludeAmbiguous: false,
};

const DEFAULT_PASSPHRASE_OPTIONS: Required<PassphraseOptions> = {
  wordCount: 6,
  separator: "-",
  capitalize: false,
  includeNumber: false,
};

export class PopupController {
  private readonly env: PopupEnvironment;
  private readonly listeners = new Set<PopupStateListener>();
  private pendingReprompt: PendingReprompt | null = null;
  private readonly verifiedItemIds = new Set<string>();
  private state: PopupState;

  constructor(env: PopupEnvironment) {
    this.env = env;
    this.state = {
      loading: true,
      busyAction: null,
      status: null,
      settings: { ...DEFAULT_SETTINGS },
      preferences: { autoCopyTotp: false },
      extensionId: env.getExtensionId(),
      activeTab: { id: null, url: null, title: null },
      activeViewTab: "matches",
      showSettingsInAuth: false,
      notice: null,
      authStep: "credentials",
      twoFactorChallenge: null,
      pendingSignIn: null,
      biometricAutoAttempted: false,
      matches: [],
      matchesLoading: false,
      searchQuery: "",
      typeFilter: "all",
      folderFilter: null,
      folders: [],
      foldersUnsupported: false,
      searchResults: [],
      searchLoading: false,
      selectedItem: null,
      cardPage: null,
      cardConsent: null,
      revealedSecrets: [],
      itemFormMode: "none",
      editingItem: null,
      itemFormDraft: null,
      reprompt: null,
      totpByItemId: {},
      generatorMode: "password",
      passwordOptions: structuredClone(DEFAULT_PASSWORD_OPTIONS),
      passphraseOptions: structuredClone(DEFAULT_PASSPHRASE_OPTIONS),
      generatedValue: "",
      watchtowerReport: null,
      watchtowerUnsupported: false,
      watchtowerLoading: false,
    };
  }

  getState(): PopupState {
    return this.state;
  }

  subscribe(listener: PopupStateListener): () => void {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  private resetRepromptSession(): void {
    this.pendingReprompt = null;
    this.verifiedItemIds.clear();
  }

  private setState(patch: Partial<PopupState>): void {
    if (patch.status && patch.status.status !== "unlocked") {
      this.resetRepromptSession();
      patch = { ...patch, reprompt: null, cardPage: null };
    }
    this.state = { ...this.state, ...patch };
    for (const listener of this.listeners) {
      listener(this.state);
    }
  }

  private setNotice(notice: PopupNotice | null): void {
    this.setState({ notice });
  }

  private errorNotice(message: string, extraSecrets: readonly string[] = []): PopupNotice {
    return {
      kind: "error",
      message: redactSecrets(message, extraSecrets),
    };
  }

  async initialize(): Promise<void> {
    this.setState({ loading: true, notice: null });
    try {
      const [settingsRes, preferences, activeTab, statusRes] = await Promise.all([
        this.env.sendRuntimeMessage({ type: "vault:getSettings" }),
        this.env.loadPreferences(),
        this.env.getActiveTab(),
        this.env.sendRuntimeMessage({ type: "vault:getStatus" }),
      ]);

      const settings = settingsRes.ok ? settingsRes.result : { ...DEFAULT_SETTINGS };
      const status = statusRes.ok ? statusRes.result : null;
      const notice = statusRes.ok ? null : this.errorNotice(statusRes.error.message);

      this.setState({
        loading: false,
        settings,
        preferences,
        activeTab,
        status,
        notice,
        extensionId: this.env.getExtensionId(),
      });

      if (
        status &&
        status.status === "locked" &&
        status.transport === "native" &&
        status.canUnlockWithBiometrics &&
        !this.state.biometricAutoAttempted
      ) {
        this.setState({ biometricAutoAttempted: true });
        await this.unlockWithBiometrics();
        return;
      }

      if (status && status.status === "unlocked") {
        await this.loadUnlockedData();
      }
    } catch (error) {
      this.setState({
        loading: false,
        notice: this.errorNotice(safeErrorMessage(error)),
      });
    }
  }

  private async loadUnlockedData(): Promise<void> {
    await Promise.all([
      this.refreshMatches(),
      this.loadFolders(),
      this.runSearch(),
    ]);
  }

  async refreshStatus(): Promise<void> {
    const res = await this.env.sendRuntimeMessage({ type: "vault:getStatus" });
    if (!res.ok) {
      this.setNotice(this.errorNotice(res.error.message));
      return;
    }
    this.setState({ status: res.result });
    if (res.result.status === "unlocked") {
      await this.loadUnlockedData();
    }
  }

  setShowSettingsInAuth(show: boolean): void {
    this.setState({ showSettingsInAuth: show, notice: null });
  }

  async setActiveViewTab(tab: PopupTab): Promise<void> {
    this.setState({ activeViewTab: tab, notice: null });
    if (tab === "watchtower" && !this.state.watchtowerReport && !this.state.watchtowerUnsupported) {
      await this.loadWatchtower();
    }
    if (tab === "generator" && !this.state.generatedValue) {
      if (this.state.generatorMode === "password") {
        await this.generatePassword();
      } else {
        await this.generatePassphrase();
      }
    }
  }

  async unlockWithBiometrics(): Promise<void> {
    this.setState({ busyAction: "biometrics", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:unlockWithBiometrics",
      reason: "Unlock Real Coffee extension vault",
    });
    if (!res.ok) {
      const kind = res.error.code === "biometricsCancelled" ? "info" : "error";
      this.setState({
        busyAction: null,
        notice: { kind, message: redactSecrets(res.error.message) },
      });
      return;
    }
    this.setState({
      busyAction: null,
      status: res.result,
      showSettingsInAuth: false,
      notice: null,
    });
    await this.loadUnlockedData();
  }

  async unlockWithPassword(masterPassword: string): Promise<void> {
    if (!masterPassword) {
      this.setNotice({ kind: "error", message: "Master password is required" });
      return;
    }
    this.setState({ busyAction: "unlockPassword", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:unlockWithPassword",
      masterPassword,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message, [masterPassword]),
      });
      return;
    }
    this.setState({
      busyAction: null,
      status: res.result,
      showSettingsInAuth: false,
      notice: null,
    });
    await this.loadUnlockedData();
  }

  async signIn(params: {
    baseUrl: string;
    email: string;
    masterPassword: string;
    twoFactor?: { provider: number; token: string; remember?: boolean };
  }): Promise<void> {
    const baseUrl = params.baseUrl.trim();
    const email = params.email.trim();
    const masterPassword = params.masterPassword;
    if (!baseUrl || !email || !masterPassword) {
      this.setNotice({
        kind: "error",
        message: "Server URL, email, and master password are required",
      });
      return;
    }

    this.setState({ busyAction: "signIn", notice: null });
    const secrets = [masterPassword, params.twoFactor?.token ?? ""].filter(Boolean);
    const res = await this.env.sendRuntimeMessage({
      type: "vault:signIn",
      baseUrl,
      email,
      masterPassword,
      twoFactor: params.twoFactor,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message, secrets),
      });
      return;
    }

    if (res.result.status === "twoFactorRequired") {
      this.setState({
        busyAction: null,
        authStep: "twoFactor",
        twoFactorChallenge: res.result.challenge,
        pendingSignIn: { baseUrl, email, masterPassword },
        notice: null,
      });
      return;
    }

    if (baseUrl !== this.state.settings.serverUrl) {
      const updated = await this.env.sendRuntimeMessage({
        type: "vault:updateSettings",
        settings: { serverUrl: baseUrl },
      });
      if (updated.ok) {
        this.setState({ settings: updated.result });
      }
    }

    this.setState({
      busyAction: null,
      status: res.result.vaultStatus,
      authStep: "credentials",
      twoFactorChallenge: null,
      pendingSignIn: null,
      showSettingsInAuth: false,
      notice: null,
    });
    await this.loadUnlockedData();
  }

  async submitTwoFactor(params: {
    provider: number;
    token: string;
    remember: boolean;
  }): Promise<void> {
    if (!this.state.pendingSignIn) {
      this.setNotice({ kind: "error", message: "Sign-in session expired; enter credentials again" });
      return;
    }
    const token = params.token.trim();
    if (!token) {
      this.setNotice({ kind: "error", message: "Verification code is required" });
      return;
    }
    await this.signIn({
      ...this.state.pendingSignIn,
      twoFactor: {
        provider: params.provider,
        token,
        remember: params.remember,
      },
    });
  }

  cancelTwoFactor(): void {
    this.setState({
      authStep: "credentials",
      twoFactorChallenge: null,
      pendingSignIn: null,
      notice: null,
    });
  }

  async lock(): Promise<void> {
    this.resetRepromptSession();
    this.setState({ busyAction: "lock", notice: null, reprompt: null });
    const res = await this.env.sendRuntimeMessage({ type: "vault:lock" });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    this.setState({
      busyAction: null,
      status: res.result,
      matches: [],
      searchResults: [],
      selectedItem: null,
      revealedSecrets: [],
      itemFormMode: "none",
      editingItem: null,
      itemFormDraft: null,
      reprompt: null,
      totpByItemId: {},
      watchtowerReport: null,
    });
  }

  async signOut(): Promise<void> {
    this.resetRepromptSession();
    this.setState({ busyAction: "signOut", notice: null, reprompt: null });
    const res = await this.env.sendRuntimeMessage({ type: "vault:signOut" });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    this.setState({
      busyAction: null,
      status: res.result,
      authStep: "credentials",
      twoFactorChallenge: null,
      pendingSignIn: null,
      matches: [],
      searchResults: [],
      selectedItem: null,
      revealedSecrets: [],
      itemFormMode: "none",
      editingItem: null,
      itemFormDraft: null,
      reprompt: null,
      totpByItemId: {},
      watchtowerReport: null,
    });
  }

  async sync(): Promise<void> {
    this.setState({ busyAction: "sync", notice: null });
    const res = await this.env.sendRuntimeMessage({ type: "vault:sync" });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    const statusRes = await this.env.sendRuntimeMessage({ type: "vault:getStatus" });
    this.setState({
      busyAction: null,
      status: statusRes.ok ? statusRes.result : this.state.status,
      notice: { kind: "success", message: `Synced ${res.result.ciphers} items` },
    });
    await this.loadUnlockedData();
    if (this.state.activeViewTab === "watchtower") {
      await this.loadWatchtower();
    }
  }

  async refreshMatches(): Promise<void> {
    const url = this.state.activeTab.url;
    if (!isWebUrl(url) || !url) {
      this.setState({ matches: [], matchesLoading: false });
      return;
    }
    this.setState({ matchesLoading: true });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:listItemsForUri",
      uri: url,
    });
    if (!res.ok) {
      this.setState({
        matchesLoading: false,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    const matches = res.result.items.filter((item) => item.isApiCredential !== true);
    this.setState({
      matchesLoading: false,
      matches,
    });
    await Promise.all(
      matches
        .filter(
          (item) =>
            item.hasTotp && (!requiresReprompt(item) || this.verifiedItemIds.has(item.id)),
        )
        .map((item) => this.loadTotpForItem(item.id)),
    );
  }

  private overBridge(): boolean {
    return this.state.status?.transport === "native";
  }

  private totpRequest(itemId: string): Extract<RuntimeRequest, { type: "vault:generateTotp" }> | null {
    if (!this.overBridge()) {
      return { type: "vault:generateTotp", itemId };
    }
    const selected = this.state.selectedItem;
    if (selected?.id === itemId && requiresReprompt(selected)) {
      const seed = selected.login?.totp;
      return seed && this.verifiedItemIds.has(itemId)
        ? { type: "vault:generateTotp", secret: seed }
        : null;
    }
    const knownProtected = [...this.state.matches, ...this.state.searchResults].some(
      (entry) => entry.id === itemId && requiresReprompt(entry),
    );
    return knownProtected ? null : { type: "vault:generateTotp", itemId };
  }

  private dropTotp(itemId: string): void {
    if (!(itemId in this.state.totpByItemId)) {
      return;
    }
    const next = { ...this.state.totpByItemId };
    delete next[itemId];
    this.setState({ totpByItemId: next });
  }

  async loadTotpForItem(itemId: string): Promise<TotpCode | null> {
    const request = this.totpRequest(itemId);
    if (!request) {
      this.dropTotp(itemId);
      return null;
    }
    const existing = this.state.totpByItemId[itemId];
    this.setState({
      totpByItemId: {
        ...this.state.totpByItemId,
        [itemId]: {
          itemId,
          code: existing?.code ?? "",
          periodSeconds: existing?.periodSeconds ?? 30,
          remainingSeconds: existing?.remainingSeconds ?? 30,
          loading: true,
        },
      },
    });

    const res = await this.env.sendRuntimeMessage(request);
    if (!res.ok) {
      this.dropTotp(itemId);
      return null;
    }
    const entry: TotpEntryState = {
      itemId,
      code: res.result.code,
      periodSeconds: res.result.periodSeconds,
      remainingSeconds: res.result.remainingSeconds,
      loading: false,
    };
    this.setState({
      totpByItemId: {
        ...this.state.totpByItemId,
        [itemId]: entry,
      },
    });
    return res.result;
  }

  async tickTotp(): Promise<void> {
    const entries = Object.values(this.state.totpByItemId);
    if (entries.length === 0) {
      return;
    }
    const nextMap: Record<string, TotpEntryState> = { ...this.state.totpByItemId };
    const toRefresh: string[] = [];

    for (const entry of entries) {
      if (entry.loading) {
        continue;
      }
      const nextRemaining = entry.remainingSeconds - 1;
      if (nextRemaining <= 0) {
        nextMap[entry.itemId] = { ...entry, remainingSeconds: 0, loading: true };
        toRefresh.push(entry.itemId);
      } else {
        nextMap[entry.itemId] = { ...entry, remainingSeconds: nextRemaining };
      }
    }

    this.setState({ totpByItemId: nextMap });
    if (toRefresh.length > 0) {
      await Promise.all(toRefresh.map((id) => this.loadTotpForItem(id)));
    }
  }

  private async resolveRepromptSubject(itemId: string): Promise<RepromptSubject | null> {
    const selected = this.state.selectedItem?.id === itemId ? this.state.selectedItem : null;
    const known =
      selected ??
      this.state.matches.find((entry) => entry.id === itemId) ??
      this.state.searchResults.find((entry) => entry.id === itemId);
    if (known) {
      return known;
    }
    const res = await this.env.sendRuntimeMessage({ type: "vault:getItem", id: itemId });
    if (!res.ok) {
      this.setNotice(this.errorNotice(res.error.message));
      return null;
    }
    return res.result.item;
  }

  private openReprompt(subject: RepromptSubject, run: RepromptRun, carriesPassword: boolean): void {
    this.pendingReprompt = { run, carriesPassword };
    this.setState({
      busyAction: null,
      reprompt: { itemId: subject.id, itemName: subject.name, busy: false, error: null },
      notice: null,
    });
  }

  private async guardReprompt(
    subject: RepromptSubject,
    run: RepromptRun,
    fetches: boolean,
  ): Promise<void> {
    const carriesPassword = fetches && (this.overBridge() || subject.requiresReprompt === true);
    if (!requiresReprompt(subject) || (!carriesPassword && this.verifiedItemIds.has(subject.id))) {
      await run(null);
      return;
    }
    this.openReprompt(subject, run, carriesPassword);
  }

  private grantIsLive(grant: PendingReprompt): boolean {
    return (
      this.pendingReprompt === grant &&
      this.state.reprompt !== null &&
      this.state.status?.status === "unlocked"
    );
  }

  private settleReprompt(itemId: string): void {
    this.pendingReprompt = null;
    this.verifiedItemIds.add(itemId);
    this.setState({ reprompt: null });
  }

  private async rejectGrant(error: VaultErrorPayload, masterPassword: string): Promise<void> {
    const prompt = this.state.reprompt;
    if (error.code === "locked" || !prompt) {
      this.resetRepromptSession();
      this.setState({ busyAction: null, reprompt: null });
      await this.refreshStatus();
      return;
    }
    this.setState({
      busyAction: null,
      reprompt: { ...prompt, busy: false, error: redactSecrets(error.message, [masterPassword]) },
    });
  }

  async submitReprompt(masterPassword: string): Promise<void> {
    const prompt = this.state.reprompt;
    const pending = this.pendingReprompt;
    if (!prompt || !pending || prompt.busy) {
      return;
    }
    if (!masterPassword) {
      this.setState({ reprompt: { ...prompt, error: "Master password is required" } });
      return;
    }
    this.setState({ reprompt: { ...prompt, busy: true, error: null } });
    if (pending.carriesPassword) {
      await pending.run(masterPassword);
      return;
    }
    const res = await this.env.sendRuntimeMessage({
      type: "vault:verifyMasterPassword",
      masterPassword,
    });
    if (!this.grantIsLive(pending)) {
      return;
    }
    if (!res.ok) {
      await this.rejectGrant(res.error, masterPassword);
      return;
    }
    this.settleReprompt(prompt.itemId);
    await pending.run(null);
  }

  cancelReprompt(): void {
    this.pendingReprompt = null;
    this.setState({ reprompt: null });
  }

  async fillItem(itemId: string): Promise<void> {
    if (this.state.activeTab.id === null) {
      this.setNotice({ kind: "error", message: "No active browser tab available to fill" });
      return;
    }
    const { selectedItem, cardPage } = this.state;
    if (selectedItem?.id === itemId && selectedItem.cipherType === "card") {
      if (!cardPage || this.state.busyAction || this.state.reprompt) {
        return;
      }
      const run: RepromptRun = (password) => this.performCardFill(selectedItem, cardPage, password);
      if (requiresReprompt(selectedItem)) {
        this.openReprompt(selectedItem, run, true);
        return;
      }
      await run(null);
      return;
    }
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(subject, (masterPassword) => this.performFill(itemId, masterPassword), true);
  }

  private async acceptRelease(
    res: RuntimeResponse<{ item: ReleasedVaultItem }>,
    grant: PendingReprompt | null,
    masterPassword: string | null,
    retry: RepromptRun,
  ): Promise<VaultItem | null> {
    if (grant && !this.grantIsLive(grant)) {
      this.setState({ busyAction: null });
      return null;
    }
    if (!res.ok) {
      if (masterPassword !== null) {
        await this.rejectGrant(res.error, masterPassword);
      } else {
        this.setState({ busyAction: null, notice: this.errorNotice(res.error.message) });
      }
      return null;
    }
    const item = res.result.item;
    if (isRepromptSummary(item)) {
      if (masterPassword !== null) {
        await this.rejectGrant(
          { code: "repromptRequired", message: "The master password was not accepted" },
          masterPassword,
        );
        return null;
      }
      this.openReprompt(item, retry, true);
      return null;
    }
    if (masterPassword !== null) {
      this.settleReprompt(item.id);
      return item;
    }
    if (requiresReprompt(item) && !this.verifiedItemIds.has(item.id)) {
      if (item.cipherType === "card") {
        this.openReprompt(item, retry, true);
      } else {
        await this.guardReprompt(item, retry, true);
      }
      return null;
    }
    return item;
  }

  private async fetchItemForRelease(
    itemId: string,
    recordUsage: boolean,
    retry: RepromptRun,
    masterPassword: string | null,
  ): Promise<VaultItem | null> {
    const grant = masterPassword === null ? null : this.pendingReprompt;
    const res = await this.env.sendRuntimeMessage({
      type: "vault:getItem",
      id: itemId,
      recordUsage,
      ...(masterPassword === null ? {} : { masterPassword }),
    });
    return this.acceptRelease(res, grant, masterPassword, retry);
  }

  private async confirmCardOrigins(
    page: CardPage,
    origins: Set<string>,
  ): Promise<ReadonlySet<string> | null> {
    try {
      return await new Promise<ReadonlySet<string> | null>((respond) => {
        this.setState({ cardConsent: { topOrigin: page.origin, origins: [...origins], respond } });
      });
    } finally {
      this.setState({ cardConsent: null });
    }
  }

  private async performCardFill(
    selected: VaultItem,
    page: CardPage,
    masterPassword: string | null,
  ): Promise<void> {
    const { status } = this.state;
    let invalidated = false;
    const invalidate = () => {
      invalidated = true;
      this.state.cardConsent?.respond(null);
    };
    const current = () =>
      !invalidated && this.state.status === status && this.state.cardPage === page &&
      this.state.selectedItem === selected && this.state.activeViewTab === "vault" &&
      this.state.itemFormMode === "none";
    if (status?.status !== "unlocked" || !current()) {
      return;
    }
    const busyAction = `fill:${selected.id}`;
    this.setState({ busyAction, notice: null });
    const retry: RepromptRun = (password) => this.performCardFill(selected, page, password);
    const failure = this.errorNotice("No card field on this page could be filled");
    const recheck = async (snapshot: CardPage): Promise<CardPage | null> => {
      const { status: fresh, frames } = await currentCardFrames(this.env, snapshot);
      if (!current() || this.state.busyAction !== busyAction) {
        return null;
      }
      if (fresh && fresh.status !== "unlocked") {
        this.setState({ status: fresh, selectedItem: null });
        return null;
      }
      if (
        !fresh || !frames.length || fresh.transport !== status.transport ||
        fresh.email !== status.email || fresh.baseUrl !== status.baseUrl
      ) {
        this.setNotice(failure);
        return null;
      }
      return { ...snapshot, frames };
    };
    const unsubscribe = this.subscribe(() => {
      if (!current() || this.state.busyAction !== busyAction) {
        invalidate();
      }
    });
    let stopWatching: (() => void) | undefined;
    try {
      stopWatching = this.env.watchCardPage(page, invalidate);
      const item = await this.fetchItemForRelease(selected.id, true, retry, masterPassword);
      if (!item || !current()) {
        return;
      }
      if (item.id !== selected.id || item.cipherType !== "card" || !item.card || item.deletedDate) {
        this.setNotice(failure);
        return;
      }
      const verified = masterPassword !== null;
      if (requiresReprompt(item) && !verified) {
        this.openReprompt(item, retry, true);
        return;
      }
      let target = await recheck(page);
      if (!target || !current()) {
        return;
      }
      const origins = new Set<string>();
      for (const frame of target.frames) {
        if (frame.fields.length && frame.origin !== page.origin) {
          origins.add(frame.origin);
        }
      }
      let approved: ReadonlySet<string> = new Set();
      if (origins.size) {
        const choice = await this.confirmCardOrigins(target, origins);
        if (!choice || !current()) {
          return;
        }
        const result = await this.env.sendRuntimeMessage({ type: "vault:getItem", id: selected.id });
        if (!current()) {
          return;
        }
        const latest = result.ok ? result.result.item : null;
        if (!latest || latest.id !== item.id || latest.cipherType !== "card") {
          this.setNotice(failure);
          return;
        }
        if (requiresReprompt(latest) && !verified) {
          this.openReprompt(latest, retry, true);
          return;
        }
        if (!isRepromptSummary(latest) && (!latest.card || latest.deletedDate || latest.revisionDate !== item.revisionDate)) {
          this.setNotice(failure);
          return;
        }
        approved = choice;
        target = await recheck(target);
        if (!target || !current()) {
          return;
        }
      }
      const filled = await fillCardFrames(this.env, target, item.card, approved);
      if (current()) {
        const message = `Filled ${filled} ${filled === 1 ? "field" : "fields"}`;
        this.setNotice(filled ? { kind: "success", message } : failure);
      }
    } catch {
      if (current()) {
        this.cancelReprompt();
        this.setNotice(failure);
      }
    } finally {
      unsubscribe();
      stopWatching?.();
      if (this.state.busyAction === busyAction) {
        this.setState({ busyAction: null });
      }
    }
  }

  private async performFill(itemId: string, masterPassword: string | null): Promise<void> {
    this.setState({ busyAction: `fill:${itemId}`, notice: null });
    const item = await this.fetchItemForRelease(
      itemId,
      true,
      (password) => this.performFill(itemId, password),
      masterPassword,
    );
    if (!item) {
      return;
    }
    let totpValue: string | null = null;
    if (item.login?.totp) {
      const cached = this.state.totpByItemId[itemId];
      if (cached && cached.code && cached.remainingSeconds > 1) {
        totpValue = cached.code;
      } else {
        const fresh = item.totpCode ?? (await this.loadTotpForItem(itemId));
        totpValue = fresh?.code ?? null;
      }
    }

    const tabId = this.state.activeTab.id;
    if (tabId === null) {
      this.setState({
        busyAction: null,
        notice: { kind: "error", message: "No active browser tab available to fill" },
      });
      return;
    }
    let filledAny = false;
    try {
      const frames = await this.env.getTabFrames(tabId);
      const frameIds = await selectMatchingFrameIds(frames, async (url) => {
        const res = await this.env.sendRuntimeMessage({ type: "vault:listItemsForUri", uri: url });
        return (
          res.ok &&
          res.result.items.some(
            (entry) =>
              entry.id === item.id && entry.domainMatched && entry.isApiCredential !== true,
          )
        );
      });
      if (frameIds.length === 0) {
        this.setState({
          busyAction: null,
          notice: { kind: "error", message: "No frame on this page matches the selected login" },
        });
        return;
      }
      for (const frameId of frameIds) {
        const answer = await this.env.sendTabMessage(
          tabId,
          {
            type: "content:fillCredentials",
            itemId: item.id,
            username: item.login?.username ?? null,
            password: item.login?.password ?? null,
            totp: totpValue,
          },
          frameId,
        );
        if (answer?.filled === true) {
          filledAny = true;
        }
      }
    } catch (error) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(
          `Unable to reach page autofill script: ${safeErrorMessage(error)}`,
        ),
      });
      return;
    }

    if (this.state.preferences.autoCopyTotp && totpValue) {
      await this.env.sendRuntimeMessage({
        type: "clipboard:copy",
        text: totpValue,
        isSensitive: true,
        itemId: item.id,
      });
    }

    const copiedTotp = this.state.preferences.autoCopyTotp && Boolean(totpValue);
    if (!filledAny) {
      this.setState({
        busyAction: null,
        notice: {
          kind: "error",
          message: copiedTotp
            ? "No field on this page could be filled; TOTP copied"
            : "No field on this page could be filled",
        },
      });
      return;
    }
    this.setState({
      busyAction: null,
      notice: {
        kind: "success",
        message: copiedTotp ? `Filled ${item.name} and copied TOTP` : `Filled ${item.name}`,
      },
    });
  }

  async copyText(
    text: string,
    label: string,
    isSensitive: boolean,
    itemId?: string,
  ): Promise<void> {
    if (!text) {
      this.setNotice({ kind: "info", message: `No ${label.toLowerCase()} to copy` });
      return;
    }
    const res = await this.env.sendRuntimeMessage({
      type: "clipboard:copy",
      text,
      isSensitive,
      ...(itemId ? { itemId } : {}),
    });
    if (!res.ok) {
      this.setNotice(this.errorNotice(res.error.message, [text]));
      return;
    }
    this.setNotice({
      kind: "success",
      message: res.result.clearScheduled
        ? `Copied ${label} (auto-clears)`
        : `Copied ${label}`,
    });
  }

  async copyItemPassword(itemId: string): Promise<void> {
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(
      subject,
      (masterPassword) => this.performCopyPassword(itemId, masterPassword),
      true,
    );
  }

  private async performCopyPassword(itemId: string, masterPassword: string | null): Promise<void> {
    const item = await this.fetchItemForRelease(
      itemId,
      true,
      (password) => this.performCopyPassword(itemId, password),
      masterPassword,
    );
    if (!item) {
      return;
    }
    const pw = item.login?.password ?? "";
    await this.copyText(pw, "password", true, itemId);
  }

  async copyItemTotp(itemId: string): Promise<void> {
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(
      subject,
      (masterPassword) => this.performCopyTotp(itemId, masterPassword),
      true,
    );
  }

  async copySelectedItemSecret(text: string, label: string, isSensitive: boolean): Promise<void> {
    const item = this.state.selectedItem;
    if (!item || !isSensitive) {
      await this.copyText(text, label, isSensitive);
      return;
    }
    await this.guardReprompt(item, () => this.copyText(text, label, true), false);
  }

  private async performCopyTotp(itemId: string, masterPassword: string | null): Promise<void> {
    const item = await this.fetchItemForRelease(
      itemId,
      false,
      (password) => this.performCopyTotp(itemId, password),
      masterPassword,
    );
    if (!item) {
      return;
    }
    const cached = this.state.totpByItemId[itemId];
    const code =
      cached && cached.code && cached.remainingSeconds > 0
        ? cached.code
        : (item.totpCode ?? (await this.loadTotpForItem(itemId)))?.code ?? "";
    await this.copyText(code, "TOTP code", true, itemId);
  }

  private async loadFolders(): Promise<void> {
    const res = await this.env.sendRuntimeMessage({ type: "vault:listFolders" });
    if (!res.ok) {
      if (res.error.code === "unsupported") {
        this.setState({ folders: [], foldersUnsupported: true, folderFilter: null });
        return;
      }
      return;
    }
    this.setState({ folders: res.result.folders, foldersUnsupported: false });
  }

  async setSearchQuery(query: string): Promise<void> {
    this.setState({ searchQuery: query });
    await this.runSearch();
  }

  async runSearch(): Promise<void> {
    this.setState({ searchLoading: true });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:searchItems",
      query: this.state.searchQuery,
      contextUri: isWebUrl(this.state.activeTab.url) ? (this.state.activeTab.url ?? undefined) : undefined,
    });
    if (!res.ok) {
      this.setState({
        searchLoading: false,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    this.setState({
      searchLoading: false,
      searchResults: res.result.items,
    });
  }

  setTypeFilter(typeFilter: VaultTypeFilter): void {
    this.setState({ typeFilter });
  }

  setFolderFilter(folderId: string | null): void {
    this.setState({ folderFilter: folderId });
  }

  async openItemDetail(itemId: string): Promise<void> {
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(
      subject,
      (masterPassword) => this.showItemDetail(itemId, masterPassword),
      true,
    );
  }

  private async showItemDetail(itemId: string, masterPassword: string | null): Promise<void> {
    this.setState({ busyAction: `detail:${itemId}`, notice: null });
    const item = await this.fetchItemForRelease(
      itemId,
      false,
      (password) => this.showItemDetail(itemId, password),
      masterPassword,
    );
    if (!item) {
      return;
    }
    await this.presentItemDetail(item);
  }

  private async presentItemDetail(item: VaultItem): Promise<void> {
    this.setState({
      busyAction: null,
      selectedItem: item,
      cardPage: null,
      revealedSecrets: [],
      itemFormMode: "none",
      editingItem: null,
    });

    if (item.cipherType === "card" && item.card) {
      const page = await findCardPage(this.env, this.state.activeTab);
      if (this.state.selectedItem === item && this.state.status?.status === "unlocked") {
        this.setState({ cardPage: page });
      }
    }
    if (item.login?.totp) {
      await this.loadTotpForItem(item.id);
    }
  }

  closeItemDetail(): void {
    this.setState({
      selectedItem: null,
      cardPage: null,
      revealedSecrets: [],
    });
  }

  toggleSecretReveal(fieldKey: string): void {
    const current = new Set(this.state.revealedSecrets);
    if (current.has(fieldKey)) {
      current.delete(fieldKey);
    } else {
      current.add(fieldKey);
    }
    this.setState({ revealedSecrets: Array.from(current) });
  }

  getItemFormDraft(): ItemFormDraft | null {
    return this.state.itemFormDraft;
  }

  setItemFormDraft(draft: ItemFormDraft | null): void {
    this.state = { ...this.state, itemFormDraft: draft };
  }

  openCreateItem(mode: Exclude<ItemFormMode, "none" | "editItem">): void {
    this.setState({
      itemFormMode: mode,
      itemFormDraft: null,
      editingItem: null,
      selectedItem: null,
      notice: null,
    });
  }

  openEditItem(item: VaultItem): void {
    this.setState({
      itemFormMode: "editItem",
      itemFormDraft: null,
      editingItem: item,
      notice: null,
    });
  }

  cancelItemForm(): void {
    this.setState({
      itemFormMode: "none",
      itemFormDraft: null,
      editingItem: null,
      notice: null,
    });
  }

  async saveVaultItem(input: SaveVaultItemInput, masterPassword: string | null = null): Promise<void> {
    const name = input.name.trim();
    if (!name) {
      this.setNotice({ kind: "error", message: "Item name is required" });
      return;
    }

    const apiCredential = input.isApiCredential === true && input.cipherType === "login";
    let sourceFields = input.fields;
    let credentialExpiry: string | null = null;
    if (apiCredential) {
      const applied = applyApiCredentialExpiry(input.fields, input.expiry ?? "");
      if (!applied.ok) {
        this.setNotice({ kind: "error", message: applied.message });
        return;
      }
      sourceFields = input.mode === "create" ? input.fields : applied.fields;
      credentialExpiry = applied.expiry;
    }

    this.setState({ busyAction: "saveItem", notice: null });
    const secrets = [
      input.password ?? "",
      input.totp ?? "",
      ...input.fields.filter((f) => f.fieldType === "hidden").map((f) => f.value),
    ].filter(Boolean);

    const normalizedFields = sourceFields
      .filter(
        (f) =>
          (f.fieldType !== "text" && f.fieldType !== "hidden") ||
          f.name.trim().length > 0 ||
          f.value.trim().length > 0,
      )
      .map((f) => ({
        name: f.name.trim() || "Field",
        fieldType: f.fieldType,
        value: f.fieldType === "linked" ? null : f.value,
        linkedId: f.linkedId,
      }));

    const existingMatchTypes = new Map<string, Array<number | null>>();
    if (input.mode === "edit") {
      for (const existing of this.state.editingItem?.login?.uris ?? []) {
        const key = existing.uri?.trim();
        if (key) {
          existingMatchTypes.set(key, [...(existingMatchTypes.get(key) ?? []), existing.matchType]);
        }
      }
    }
    const folderPatch = input.folderId === undefined ? {} : { folderId: input.folderId };

    const loginPayload =
      input.cipherType === "login"
        ? {
            username: input.username?.trim() || null,
            password: input.password || null,
            totp: input.totp?.trim() || null,
            uris: input.uris
              .map((u) => u.trim())
              .filter(Boolean)
              .map((uri) => ({
                uri,
                matchType: existingMatchTypes.get(uri)?.shift() ?? null,
              })),
          }
        : null;

    const grant = masterPassword === null ? null : this.pendingReprompt;
    const res =
      input.mode === "create" && apiCredential && loginPayload
        ? await this.env.sendRuntimeMessage({
            type: "vault:createApiCredential",
            item: {
              name,
              notes: input.notes?.trim() || null,
              favorite: input.favorite,
              folderId: input.folderId ?? null,
              login: loginPayload,
              expiry: credentialExpiry,
              extraFields: normalizedFields,
            },
          })
        : input.mode === "create"
        ? await this.env.sendRuntimeMessage({
            type: "vault:createItem",
            item: {
              cipherType: input.cipherType,
              name,
              ...folderPatch,
              favorite: input.favorite,
              notes: input.notes?.trim() || null,
              fields: normalizedFields,
              login: loginPayload,
              secureNote: input.cipherType === "secureNote" ? { noteType: 0 } : null,
            },
          })
        : await this.env.sendRuntimeMessage({
            type: "vault:updateItem",
            item: {
              id: input.id ?? "",
              name,
              ...folderPatch,
              favorite: input.favorite,
              notes: input.notes?.trim() || null,
              fields: normalizedFields,
              login: loginPayload,
              secureNote: input.cipherType === "secureNote" ? { noteType: 0 } : null,
            },
            ...(masterPassword === null ? {} : { masterPassword }),
          });

    if (grant && !this.grantIsLive(grant)) {
      this.setState({ busyAction: null });
      return;
    }
    if (!res.ok) {
      if (masterPassword !== null) {
        await this.rejectGrant(res.error, masterPassword);
        return;
      }
      if (res.error.code === "repromptRequired" && input.mode === "edit" && input.id) {
        this.openReprompt(
          { id: input.id, name: this.state.editingItem?.name ?? name, reprompt: 1 },
          (password) => this.saveVaultItem(input, password),
          true,
        );
        return;
      }
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message, secrets),
      });
      return;
    }

    const saved = res.result.item;
    if (masterPassword !== null) {
      this.settleReprompt(saved.id);
    }
    this.setState({
      busyAction: null,
      itemFormMode: "none",
      itemFormDraft: null,
      editingItem: null,
      notice: {
        kind: "success",
        message: input.mode === "create" ? `Created ${saved.name}` : `Updated ${saved.name}`,
      },
    });
    await Promise.all([this.runSearch(), this.refreshMatches()]);
    if (masterPassword !== null && !isRepromptSummary(saved)) {
      await this.presentItemDetail(saved);
      return;
    }
    await this.openItemDetail(saved.id);
  }

  setGeneratorMode(mode: "password" | "passphrase"): void {
    this.setState({ generatorMode: mode });
  }

  updatePasswordOptions(patch: Partial<PasswordOptions>): void {
    this.setState({
      passwordOptions: {
        ...this.state.passwordOptions,
        ...patch,
      },
    });
  }

  updatePassphraseOptions(patch: Partial<PassphraseOptions>): void {
    this.setState({
      passphraseOptions: {
        ...this.state.passphraseOptions,
        ...patch,
      },
    });
  }

  async generatePassword(): Promise<string | null> {
    this.setState({ busyAction: "generate", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:generatePassword",
      options: this.state.passwordOptions,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return null;
    }
    this.setState({
      busyAction: null,
      generatedValue: res.result.password,
    });
    return res.result.password;
  }

  async generatePasswordValue(): Promise<string | null> {
    const res = await this.env.sendRuntimeMessage({
      type: "vault:generatePassword",
      options: this.state.passwordOptions,
    });
    if (!res.ok) {
      this.setNotice(this.errorNotice(res.error.message));
      return null;
    }
    return res.result.password;
  }

  async generatePassphrase(): Promise<string | null> {
    this.setState({ busyAction: "generate", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:generatePassphrase",
      options: this.state.passphraseOptions,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return null;
    }
    this.setState({
      busyAction: null,
      generatedValue: res.result.passphrase,
    });
    return res.result.passphrase;
  }

  async copyGeneratedValue(): Promise<void> {
    await this.copyText(this.state.generatedValue, "generated secret", true);
  }

  async loadWatchtower(): Promise<void> {
    this.setState({ watchtowerLoading: true, watchtowerUnsupported: false });
    const res = await this.env.sendRuntimeMessage({ type: "vault:analyzeVault" });
    if (!res.ok) {
      if (res.error.code === "unsupported") {
        this.setState({
          watchtowerLoading: false,
          watchtowerUnsupported: true,
          watchtowerReport: null,
        });
        return;
      }
      this.setState({
        watchtowerLoading: false,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    this.setState({
      watchtowerLoading: false,
      watchtowerUnsupported: false,
      watchtowerReport: res.result.report,
    });
  }

  async jumpToWatchtowerItem(itemId: string): Promise<void> {
    this.setState({ activeViewTab: "vault" });
    await this.openItemDetail(itemId);
  }

  async updateSettings(patch: Partial<ExtensionSettings>): Promise<void> {
    this.setState({ busyAction: "settings", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:updateSettings",
      settings: patch,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    this.setState({
      busyAction: null,
      settings: res.result,
      notice: { kind: "success", message: "Settings saved" },
    });
    if (patch.transportPreference !== undefined) {
      await this.refreshStatus();
    }
  }

  async setAutoCopyTotp(enabled: boolean): Promise<void> {
    const next = { ...this.state.preferences, autoCopyTotp: enabled };
    await this.env.savePreferences(next);
    this.setState({
      preferences: next,
      notice: { kind: "success", message: "Settings saved" },
    });
  }

  async copyExtensionId(): Promise<void> {
    await this.copyText(this.state.extensionId, "Extension ID", false);
  }
}
