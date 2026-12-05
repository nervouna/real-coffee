import type { TabFrame } from "../shared/frames.ts";
import type {
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../shared/messages.ts";
import type {
  ExtensionSettings,
  ExtractedApiKeyField,
  FieldType,
  PassphraseOptions,
  PasswordOptions,
  TwoFactorChallenge,
  VaultFolder,
  VaultItem,
  VaultItemSummary,
  VaultStatus,
  WatchtowerReport,
} from "../shared/types.ts";

export type PopupTab = "matches" | "vault" | "generator" | "watchtower" | "settings";

export type VaultTypeFilter = "all" | "login" | "apiKey" | "secureNote";

export type AuthStep = "credentials" | "twoFactor";

export type ItemFormMode =
  | "none"
  | "createLogin"
  | "createSecureNote"
  | "createApiKey"
  | "editItem";

export interface PopupNotice {
  kind: "info" | "success" | "error";
  message: string;
}

export interface TotpEntryState {
  itemId: string;
  code: string;
  periodSeconds: number;
  remainingSeconds: number;
  loading: boolean;
}

export interface PopupPreferences {
  autoCopyTotp: boolean;
}

export interface ApiKeyViewData {
  itemId: string;
  name: string;
  providerBaseUrl: string | null;
  header: string | null;
  primarySecret: ExtractedApiKeyField | null;
  extraFields: ExtractedApiKeyField[];
  notes: string | null;
}

export interface ActiveTabInfo {
  id: number | null;
  url: string | null;
  title: string | null;
}

export interface PendingSignIn {
  baseUrl: string;
  email: string;
  masterPassword: string;
}

export interface ItemFormFieldDraft {
  name: string;
  fieldType: FieldType;
  value: string;
  linkedId: number | null;
}

export interface ItemFormDraft {
  cipherType: "login" | "secureNote";
  name: string;
  username: string;
  password: string;
  totp: string;
  urisText: string;
  notes: string;
  favorite: boolean;
  folderId: string | null;
  fields: ItemFormFieldDraft[];
}

export interface RepromptPrompt {
  itemId: string;
  itemName: string;
  busy: boolean;
  error: string | null;
}

export interface SaveVaultItemInput {
  mode: "create" | "edit";
  id?: string;
  cipherType: "login" | "secureNote";
  name: string;
  username: string | null;
  password: string | null;
  totp: string | null;
  uris: string[];
  notes: string | null;
  favorite: boolean;
  folderId?: string | null;
  fields: ItemFormFieldDraft[];
}

export interface QuickApiKeyInput {
  name: string;
  providerBaseUrl: string;
  apiKey: string;
  header: string;
  notes: string;
  favorite: boolean;
  folderId: string | null;
}

export interface PopupState {
  loading: boolean;
  busyAction: string | null;
  status: VaultStatus | null;
  settings: ExtensionSettings;
  preferences: PopupPreferences;
  extensionId: string;
  activeTab: ActiveTabInfo;
  activeViewTab: PopupTab;
  showSettingsInAuth: boolean;
  notice: PopupNotice | null;
  authStep: AuthStep;
  twoFactorChallenge: TwoFactorChallenge | null;
  pendingSignIn: PendingSignIn | null;
  biometricAutoAttempted: boolean;
  matches: VaultItemSummary[];
  matchesLoading: boolean;
  searchQuery: string;
  typeFilter: VaultTypeFilter;
  folderFilter: string | null;
  folders: VaultFolder[];
  foldersUnsupported: boolean;
  searchResults: VaultItemSummary[];
  searchLoading: boolean;
  apiKeyItemIds: string[];
  apiKeyListUnsupported: boolean;
  selectedItem: VaultItem | null;
  selectedItemApiKey: ApiKeyViewData | null;
  revealedSecrets: string[];
  itemFormMode: ItemFormMode;
  editingItem: VaultItem | null;
  itemFormDraft: ItemFormDraft | null;
  reprompt: RepromptPrompt | null;
  totpByItemId: Record<string, TotpEntryState>;
  generatorMode: "password" | "passphrase";
  passwordOptions: Required<PasswordOptions>;
  passphraseOptions: Required<PassphraseOptions>;
  generatedValue: string;
  watchtowerReport: WatchtowerReport | null;
  watchtowerUnsupported: boolean;
  watchtowerLoading: boolean;
}

export interface PopupEnvironment {
  sendRuntimeMessage<K extends RuntimeRequest["type"]>(
    request: Extract<RuntimeRequest, { type: K }>,
  ): Promise<RuntimeResponseFor<K>>;
  getActiveTab(): Promise<ActiveTabInfo>;
  getTabFrames(tabId: number): Promise<TabFrame[]>;
  sendTabMessage(
    tabId: number,
    message: ContentScriptPushMessage,
    frameId: number,
  ): Promise<void>;
  loadPreferences(): Promise<PopupPreferences>;
  savePreferences(prefs: PopupPreferences): Promise<void>;
  getExtensionId(): string;
  nowMs(): number;
}
