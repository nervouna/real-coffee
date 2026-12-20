import type { CardField, CardSuggestion, CardValue } from "./card.ts";
import type {
  ExtensionSettings,
  NewApiCredential,
  NewVaultItem,
  PasskeyAssertParams,
  PasskeyAssertResult,
  PasskeyCreateParams,
  PasskeyCreateResult,
  PasskeySummary,
  PassphraseOptions,
  PasswordOptions,
  ReleasedVaultItem,
  SignInResult,
  SyncResult,
  TotpCode,
  UpdateVaultItem,
  UriMatchMode,
  VaultErrorPayload,
  VaultFolder,
  VaultItem,
  VaultItemSummary,
  VaultStatus,
  WatchtowerReport,
} from "./types.ts";

export interface TwoFactorSubmitParams {
  provider: number;
  token: string;
  remember?: boolean;
}

export interface PendingCaptureInput {
  title: string;
  username: string;
  password: string;
}

export interface PendingCapture extends PendingCaptureInput {
  origin: string;
}

export type RuntimeRequest =
  | { type: "vault:getStatus"; cardFill?: true }
  | { type: "vault:getSettings" }
  | { type: "vault:updateSettings"; settings: Partial<ExtensionSettings> }
  | {
      type: "vault:signIn";
      baseUrl: string;
      email: string;
      masterPassword: string;
      twoFactor?: TwoFactorSubmitParams;
    }
  | { type: "vault:signOut" }
  | { type: "vault:unlockWithPassword"; masterPassword: string }
  | { type: "vault:unlockWithBiometrics"; reason?: string }
  | { type: "vault:lock" }
  | { type: "vault:requestQuickFill" }
  | { type: "vault:inlineCards"; anchor: CardField }
  | { type: "vault:fillInlineCard"; menu: string; index: number }
  | { type: "vault:receiveInlineCard"; delivery: string; fields: CardField[] }
  | { type: "vault:sync" }
  | { type: "vault:listItemsForUri"; uri: string; matchMode?: UriMatchMode }
  | { type: "vault:listPasskeyTargets"; uri: string }
  | { type: "vault:searchItems"; query: string; contextUri?: string; includeDeleted?: boolean }
  | {
      type: "vault:getItem";
      id: string;
      recordUsage?: boolean;
      includeDeleted?: boolean;
      userInitiated?: boolean;
      masterPassword?: string;
    }
  | { type: "vault:listFolders" }
  | {
      type: "vault:generateTotp";
      itemId?: string;
      secret?: string;
      timestampSecs?: number;
      masterPassword?: string;
    }
  | { type: "vault:createItem"; item: NewVaultItem }
  | { type: "vault:createApiCredential"; item: NewApiCredential }
  | { type: "vault:updateItem"; item: UpdateVaultItem; masterPassword?: string }
  | { type: "vault:generatePassword"; options?: PasswordOptions }
  | { type: "vault:generatePassphrase"; options?: PassphraseOptions }
  | { type: "vault:analyzeVault" }
  | { type: "vault:listPasskeysForRp"; rpId: string; allowCredentialIds?: string[] }
  | { type: "vault:createPasskey"; request: PasskeyCreateParams }
  | { type: "vault:assertPasskey"; request: PasskeyAssertParams }
  | { type: "vault:touchActivity" }
  | { type: "vault:verifyMasterPassword"; masterPassword: string }
  | { type: "vault:submitRepromptVerification"; ceremonyId: string; masterPassword: string }
  | { type: "vault:describeRepromptCeremony"; ceremonyId: string }
  | { type: "vault:getCapturePolicy" }
  | { type: "vault:stashCapture"; capture: PendingCaptureInput }
  | { type: "vault:takeCapture" }
  | { type: "vault:discardCapture" }
  | {
      type: "clipboard:copy";
      text: string;
      clearAfterSeconds?: number;
      isSensitive?: boolean;
      itemId?: string;
    }
  | { type: "clipboard:clear" };

export type RuntimeResultMap = {
  "vault:getStatus": VaultStatus & { cardSession?: string };
  "vault:getSettings": ExtensionSettings;
  "vault:updateSettings": ExtensionSettings;
  "vault:signIn": SignInResult;
  "vault:signOut": VaultStatus;
  "vault:unlockWithPassword": VaultStatus;
  "vault:unlockWithBiometrics": VaultStatus;
  "vault:lock": VaultStatus;
  "vault:requestQuickFill": { frameIds: number[] };
  "vault:inlineCards": { menu: string; cards: CardSuggestion[] } | null;
  "vault:fillInlineCard": { filled: number; reprompt?: true };
  "vault:receiveInlineCard": CardValue[];
  "vault:sync": SyncResult;
  "vault:listItemsForUri": { items: VaultItemSummary[] };
  "vault:listPasskeyTargets": { items: VaultItemSummary[] };
  "vault:searchItems": { items: VaultItemSummary[] };
  "vault:getItem": { item: ReleasedVaultItem };
  "vault:listFolders": { folders: VaultFolder[] };
  "vault:generateTotp": TotpCode;
  "vault:createItem": { item: ReleasedVaultItem };
  "vault:createApiCredential": { item: ReleasedVaultItem };
  "vault:updateItem": { item: ReleasedVaultItem };
  "vault:generatePassword": { password: string };
  "vault:generatePassphrase": { passphrase: string };
  "vault:analyzeVault": { report: WatchtowerReport };
  "vault:listPasskeysForRp": { passkeys: PasskeySummary[] };
  "vault:createPasskey": PasskeyCreateResult;
  "vault:assertPasskey": PasskeyAssertResult;
  "vault:touchActivity": { ok: true };
  "vault:verifyMasterPassword": { verified: true };
  "vault:submitRepromptVerification": { verified: true };
  "vault:describeRepromptCeremony": { origin: string; itemName: string };
  "vault:getCapturePolicy": { allowed: boolean };
  "vault:stashCapture": { stashed: true };
  "vault:takeCapture": { capture: PendingCapture | null };
  "vault:discardCapture": { discarded: true };
  "clipboard:copy": { copied: true; clearScheduled: boolean };
  "clipboard:clear": { cleared: boolean };
};

export type RuntimeResponse<T = unknown> =
  | { ok: true; result: T }
  | { ok: false; error: VaultErrorPayload };

export type RuntimeResponseFor<K extends RuntimeRequest["type"]> = RuntimeResponse<
  RuntimeResultMap[K]
>;

export type ContentScriptPushMessage =
  | { type: "content:quickFill" }
  | {
      type: "content:fillCredentials";
      itemId: string;
      username?: string | null;
      password?: string | null;
      totp?: string | null;
    }
  | { type: "content:copyToClipboard"; text: string }
  | { type: "content:clearClipboard" };

export interface ContentFillAnswer {
  ok: boolean;
  filled: boolean;
}

export type OffscreenMessage =
  | { type: "offscreen:copyToClipboard"; text: string }
  | { type: "offscreen:clearClipboard" };
