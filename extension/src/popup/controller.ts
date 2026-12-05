import { selectMatchingFrameIds } from "../shared/frames.ts";
import { redactSecrets, safeErrorMessage } from "../shared/redact.ts";
import {
  DEFAULT_SETTINGS,
  type ExtensionSettings,
  type NewApiKeyField,
  type PassphraseOptions,
  type PasswordOptions,
  type TotpCode,
  type VaultItem,
  type VaultItemSummary,
} from "../shared/types.ts";
import { extractApiKeyView, isWebUrl } from "./format.ts";
import type {
  ItemFormDraft,
  ItemFormMode,
  PopupEnvironment,
  PopupNotice,
  PopupState,
  PopupTab,
  QuickApiKeyInput,
  SaveVaultItemInput,
  TotpEntryState,
  VaultTypeFilter,
} from "./types.ts";

export type PopupStateListener = (state: PopupState) => void;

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
  private pendingReprompt: (() => Promise<void>) | null = null;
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
      apiKeyItemIds: [],
      apiKeyListUnsupported: false,
      selectedItem: null,
      selectedItemApiKey: null,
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
      patch = { ...patch, reprompt: null };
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
      this.loadApiKeyIds(),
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
      selectedItemApiKey: null,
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
      selectedItemApiKey: null,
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
    this.setState({
      matchesLoading: false,
      matches: res.result.items,
    });
    await Promise.all(
      res.result.items
        .filter(
          (item) =>
            item.hasTotp && (item.reprompt !== 1 || this.verifiedItemIds.has(item.id)),
        )
        .map((item) => this.loadTotpForItem(item.id)),
    );
  }

  async loadTotpForItem(itemId: string): Promise<TotpCode | null> {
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

    const res = await this.env.sendRuntimeMessage({
      type: "vault:generateTotp",
      itemId,
    });
    if (!res.ok) {
      const next = { ...this.state.totpByItemId };
      delete next[itemId];
      this.setState({ totpByItemId: next });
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

  private async resolveRepromptSubject(
    itemId: string,
  ): Promise<{ id: string; name: string; reprompt: number | null } | null> {
    const selected = this.state.selectedItem?.id === itemId ? this.state.selectedItem : null;
    const known =
      selected ??
      this.state.matches.find((entry) => entry.id === itemId) ??
      this.state.searchResults.find((entry) => entry.id === itemId);
    if (known) {
      return { id: known.id, name: known.name, reprompt: known.reprompt };
    }
    const res = await this.env.sendRuntimeMessage({ type: "vault:getItem", id: itemId });
    if (!res.ok) {
      this.setNotice(this.errorNotice(res.error.message));
      return null;
    }
    return {
      id: res.result.item.id,
      name: res.result.item.name,
      reprompt: res.result.item.reprompt,
    };
  }

  private async guardReprompt(
    subject: { id: string; name: string; reprompt: number | null },
    run: () => Promise<void>,
  ): Promise<void> {
    if (subject.reprompt !== 1 || this.verifiedItemIds.has(subject.id)) {
      await run();
      return;
    }
    if (this.state.status?.transport === "native") {
      this.setNotice({
        kind: "error",
        message:
          "This item requires your master password, which the desktop bridge cannot verify yet. Open it in the Real Coffee app instead.",
      });
      return;
    }
    this.pendingReprompt = run;
    this.setState({
      reprompt: { itemId: subject.id, itemName: subject.name, busy: false, error: null },
      notice: null,
    });
  }

  async submitReprompt(masterPassword: string): Promise<void> {
    const prompt = this.state.reprompt;
    const run = this.pendingReprompt;
    if (!prompt || !run || prompt.busy) {
      return;
    }
    if (!masterPassword) {
      this.setState({ reprompt: { ...prompt, error: "Master password is required" } });
      return;
    }
    this.setState({ reprompt: { ...prompt, busy: true, error: null } });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:verifyMasterPassword",
      masterPassword,
    });
    if (this.pendingReprompt !== run || this.state.status?.status !== "unlocked") {
      return;
    }
    if (!res.ok) {
      this.setState({
        reprompt: {
          ...prompt,
          busy: false,
          error: redactSecrets(res.error.message, [masterPassword]),
        },
      });
      return;
    }
    this.pendingReprompt = null;
    this.verifiedItemIds.add(prompt.itemId);
    this.setState({ reprompt: null });
    await run();
  }

  cancelReprompt(): void {
    this.pendingReprompt = null;
    this.setState({ reprompt: null });
  }

  async fillItem(itemId: string): Promise<void> {
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(subject, () => this.performFill(itemId));
  }

  private async fetchItemForRelease(
    itemId: string,
    recordUsage: boolean,
    retry: () => Promise<void>,
  ): Promise<VaultItem | null> {
    const res = await this.env.sendRuntimeMessage({
      type: "vault:getItem",
      id: itemId,
      recordUsage,
    });
    if (!res.ok) {
      this.setState({ busyAction: null, notice: this.errorNotice(res.error.message) });
      return null;
    }
    const item = res.result.item;
    if (item.reprompt === 1 && !this.verifiedItemIds.has(item.id)) {
      this.setState({ busyAction: null });
      await this.guardReprompt(item, retry);
      return null;
    }
    return item;
  }

  private async performFill(itemId: string): Promise<void> {
    if (this.state.activeTab.id === null) {
      this.setNotice({ kind: "error", message: "No active browser tab available to fill" });
      return;
    }
    this.setState({ busyAction: `fill:${itemId}`, notice: null });
    const item = await this.fetchItemForRelease(itemId, true, () => this.performFill(itemId));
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

    try {
      const tabId = this.state.activeTab.id;
      const frames = await this.env.getTabFrames(tabId);
      const frameIds = await selectMatchingFrameIds(frames, async (url) => {
        const res = await this.env.sendRuntimeMessage({ type: "vault:listItemsForUri", uri: url });
        return res.ok && res.result.items.some((entry) => entry.id === item.id && entry.domainMatched);
      });
      if (frameIds.length === 0) {
        this.setState({
          busyAction: null,
          notice: { kind: "error", message: "No frame on this page matches the selected login" },
        });
        return;
      }
      for (const frameId of frameIds) {
        await this.env.sendTabMessage(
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

    this.setState({
      busyAction: null,
      notice: {
        kind: "success",
        message:
          this.state.preferences.autoCopyTotp && totpValue
            ? `Filled ${item.name} and copied TOTP`
            : `Filled ${item.name}`,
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
    await this.guardReprompt(subject, () => this.performCopyPassword(itemId));
  }

  private async performCopyPassword(itemId: string): Promise<void> {
    const item = await this.fetchItemForRelease(itemId, true, () =>
      this.performCopyPassword(itemId),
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
    await this.guardReprompt(subject, () => this.performCopyTotp(itemId));
  }

  async copySelectedItemSecret(text: string, label: string, isSensitive: boolean): Promise<void> {
    const item = this.state.selectedItem;
    if (!item || !isSensitive) {
      await this.copyText(text, label, isSensitive);
      return;
    }
    await this.guardReprompt(item, () => this.copyText(text, label, true));
  }

  private async performCopyTotp(itemId: string): Promise<void> {
    const item = await this.fetchItemForRelease(itemId, false, () =>
      this.performCopyTotp(itemId),
    );
    if (!item) {
      return;
    }
    const cached = this.state.totpByItemId[itemId];
    const code =
      cached && cached.code && cached.remainingSeconds > 0
        ? cached.code
        : (await this.loadTotpForItem(itemId))?.code ?? "";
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

  private async loadApiKeyIds(): Promise<void> {
    const res = await this.env.sendRuntimeMessage({ type: "vault:listApiKeyNotes" });
    if (!res.ok) {
      if (res.error.code === "unsupported") {
        this.setState({ apiKeyListUnsupported: true });
        return;
      }
      return;
    }
    this.setState({
      apiKeyListUnsupported: false,
      apiKeyItemIds: res.result.notes.map((note) => note.itemId),
    });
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
    if (this.state.typeFilter === "apiKey" && this.state.apiKeyListUnsupported) {
      await this.detectApiKeysFromSummaries(res.result.items);
    }
  }

  private async detectApiKeysFromSummaries(summaries: readonly VaultItemSummary[]): Promise<void> {
    const known = new Set(this.state.apiKeyItemIds);
    const noteCandidates = summaries.filter(
      (item) => item.cipherType === "secureNote" && !known.has(item.id),
    );
    if (noteCandidates.length === 0) {
      return;
    }
    const detected = await Promise.all(
      noteCandidates.map(async (summary) => {
        const itemRes = await this.env.sendRuntimeMessage({
          type: "vault:getItem",
          id: summary.id,
        });
        if (!itemRes.ok) {
          return null;
        }
        const extRes = await this.env.sendRuntimeMessage({
          type: "vault:extractApiKeyNote",
          item: itemRes.result.item,
        });
        if (extRes.ok && extRes.result.apiKeyNote) {
          return summary.id;
        }
        return null;
      }),
    );
    for (const id of detected) {
      if (id) {
        known.add(id);
      }
    }
    this.setState({ apiKeyItemIds: Array.from(known) });
  }

  async setTypeFilter(typeFilter: VaultTypeFilter): Promise<void> {
    this.setState({ typeFilter });
    if (typeFilter === "apiKey" && this.state.apiKeyListUnsupported) {
      await this.detectApiKeysFromSummaries(this.state.searchResults);
    }
  }

  setFolderFilter(folderId: string | null): void {
    this.setState({ folderFilter: folderId });
  }

  async openItemDetail(itemId: string): Promise<void> {
    const subject = await this.resolveRepromptSubject(itemId);
    if (!subject) {
      return;
    }
    await this.guardReprompt(subject, () => this.showItemDetail(itemId));
  }

  private async showItemDetail(itemId: string): Promise<void> {
    this.setState({ busyAction: `detail:${itemId}`, notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:getItem",
      id: itemId,
    });
    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message),
      });
      return;
    }
    const item = res.result.item;
    if (item.reprompt === 1 && !this.verifiedItemIds.has(item.id)) {
      this.setState({ busyAction: null });
      await this.guardReprompt(item, () => this.showItemDetail(itemId));
      return;
    }
    let apiKeyView = null;
    if (item.cipherType === "secureNote") {
      const extRes = await this.env.sendRuntimeMessage({
        type: "vault:extractApiKeyNote",
        item,
      });
      if (extRes.ok && extRes.result.apiKeyNote) {
        apiKeyView = extractApiKeyView(item, extRes.result.apiKeyNote);
        if (!this.state.apiKeyItemIds.includes(item.id)) {
          this.setState({ apiKeyItemIds: [...this.state.apiKeyItemIds, item.id] });
        }
      }
    }

    this.setState({
      busyAction: null,
      selectedItem: item,
      selectedItemApiKey: apiKeyView,
      revealedSecrets: [],
      itemFormMode: "none",
      editingItem: null,
    });

    if (item.login?.totp) {
      await this.loadTotpForItem(item.id);
    }
  }

  closeItemDetail(): void {
    this.setState({
      selectedItem: null,
      selectedItemApiKey: null,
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
      selectedItemApiKey: null,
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

  async saveVaultItem(input: SaveVaultItemInput): Promise<void> {
    const name = input.name.trim();
    if (!name) {
      this.setNotice({ kind: "error", message: "Item name is required" });
      return;
    }

    this.setState({ busyAction: "saveItem", notice: null });
    const secrets = [
      input.password ?? "",
      input.totp ?? "",
      ...input.fields.filter((f) => f.fieldType === "hidden").map((f) => f.value),
    ].filter(Boolean);

    const normalizedFields = input.fields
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

    const res =
      input.mode === "create"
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
          });

    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message, secrets),
      });
      return;
    }

    this.setState({
      busyAction: null,
      itemFormMode: "none",
      itemFormDraft: null,
      editingItem: null,
      notice: {
        kind: "success",
        message: input.mode === "create" ? `Created ${res.result.item.name}` : `Updated ${res.result.item.name}`,
      },
    });
    await Promise.all([this.runSearch(), this.refreshMatches(), this.loadApiKeyIds()]);
    await this.openItemDetail(res.result.item.id);
  }

  async saveQuickApiKey(input: QuickApiKeyInput): Promise<void> {
    const name = input.name.trim();
    const apiKey = input.apiKey.trim();
    if (!name || !apiKey) {
      this.setNotice({ kind: "error", message: "Name and API Key are required" });
      return;
    }

    const extraFields: NewApiKeyField[] = [];
    if (input.providerBaseUrl.trim()) {
      extraFields.push({
        name: "Provider / Base URL",
        value: input.providerBaseUrl.trim(),
        secret: false,
      });
    }
    if (input.header.trim()) {
      extraFields.push({
        name: "Header",
        value: input.header.trim(),
        secret: false,
      });
    }

    this.setState({ busyAction: "createApiKey", notice: null });
    const res = await this.env.sendRuntimeMessage({
      type: "vault:createApiKeyNote",
      spec: {
        name,
        credential: apiKey,
        credentialFieldName: "API Key",
        extraFields,
        notes: input.notes.trim() || null,
        favorite: input.favorite,
        folderId: input.folderId,
      },
    });

    if (!res.ok) {
      this.setState({
        busyAction: null,
        notice: this.errorNotice(res.error.message, [apiKey]),
      });
      return;
    }

    const knownIds = new Set(this.state.apiKeyItemIds);
    knownIds.add(res.result.item.id);
    this.setState({
      busyAction: null,
      itemFormMode: "none",
      apiKeyItemIds: Array.from(knownIds),
      notice: { kind: "success", message: `Saved API Key ${res.result.item.name}` },
    });
    await this.runSearch();
    await this.openItemDetail(res.result.item.id);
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
