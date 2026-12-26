import type { CardMessage } from "../shared/card.ts";
import type { CardPage } from "./cardFill.ts";
import type { TabFrame } from "../shared/frames.ts";
import type {
  ContentFillAnswer,
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponseFor,
} from "../shared/messages.ts";
import type {
  ExtensionSettings,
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

export type VaultTypeFilter = "all" | "login" | "secureNote" | "apiCredential";

export type AuthStep = "credentials" | "twoFactor";

export type ItemFormMode =
  | "none"
  | "createLogin"
  | "createSecureNote"
  | "createApiCredential"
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
  managed?: "marker" | "expiry";
}

export interface ItemFormDraft {
  cipherType: "login" | "secureNote";
  isApiCredential?: boolean;
  expiry?: string;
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
  isApiCredential?: boolean;
  expiry?: string;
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

export interface CardConsent {
  topOrigin: string;
  origins: string[];
  respond: (approved: ReadonlySet<string> | null) => void;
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
  selectedItem: VaultItem | null;
  cardPage: CardPage | null;
  cardConsent: CardConsent | null;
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
  watchCardPage(page: CardPage, invalidate: () => void): () => void;
  sendCardMessage(tabId: number, frameId: number, documentId: string, message: CardMessage): Promise<unknown>;
  sendTabMessage(
    tabId: number,
    message: ContentScriptPushMessage,
    frameId: number,
  ): Promise<ContentFillAnswer | null>;
  loadPreferences(): Promise<PopupPreferences>;
  savePreferences(prefs: PopupPreferences): Promise<void>;
  getExtensionId(): string;
  nowMs(): number;
}
