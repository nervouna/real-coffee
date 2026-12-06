import { redactSecrets } from "./redact.ts";

export type VaultLockState = "signedOut" | "locked" | "unlocked";
export type VaultTransportPreference = "auto" | "native" | "wasm";
export type ActiveVaultTransport = "native" | "wasm";

export type CipherType =
  | "login"
  | "secureNote"
  | "card"
  | "identity"
  | "sshKey"
  | `other:${number}`;

export type FieldType = "text" | "hidden" | "boolean" | "linked" | `other:${number}`;

export type UriMatchMode =
  | "baseDomain"
  | "host"
  | "startsWith"
  | "exact"
  | "regularExpression"
  | "never";

export type MatchedField =
  | "domainContext"
  | "name"
  | "username"
  | "uriHost"
  | "folder"
  | "customField"
  | "notes";

export interface VaultLoginUri {
  uri: string | null;
  matchType: number | null;
}

export interface VaultField {
  name: string | null;
  fieldType: FieldType;
  value: string | null;
  linkedId: number | null;
}

export interface VaultFido2Credential {
  credentialId: string | null;
  keyType: string | null;
  keyAlgorithm: string | null;
  keyCurve: string | null;
  keyValue: string | null;
  rpId: string | null;
  userHandle: string | null;
  userName: string | null;
  counter: string | null;
  rpName: string | null;
  userDisplayName: string | null;
  discoverable: string | null;
  creationDate: string | null;
}

export interface VaultLogin {
  username: string | null;
  password: string | null;
  totp: string | null;
  uris: VaultLoginUri[];
  passwordRevisionDate?: string | null;
  fido2Credentials?: VaultFido2Credential[];
}

export interface VaultSecureNote {
  noteType: number;
}

export interface VaultCard {
  cardholderName: string | null;
  brand: string | null;
  number: string | null;
  expMonth: string | null;
  expYear: string | null;
  code: string | null;
}

export interface VaultIdentity {
  title: string | null;
  firstName: string | null;
  middleName: string | null;
  lastName: string | null;
  address1: string | null;
  address2: string | null;
  address3: string | null;
  city: string | null;
  state: string | null;
  postalCode: string | null;
  country: string | null;
  company: string | null;
  email: string | null;
  phone: string | null;
  ssn: string | null;
  username: string | null;
  passportNumber: string | null;
  licenseNumber: string | null;
}

export interface VaultPasswordHistory {
  password: string | null;
  lastUsedDate: string | null;
}

export interface TotpCode {
  code: string;
  periodSeconds: number;
  remainingSeconds: number;
}

export interface VaultItem {
  id: string;
  organizationId: string | null;
  folderId: string | null;
  cipherType: CipherType;
  name: string;
  notes: string | null;
  favorite: boolean;
  reprompt: number | null;
  fields: VaultField[];
  login: VaultLogin | null;
  secureNote: VaultSecureNote | null;
  card: VaultCard | null;
  identity: VaultIdentity | null;
  totpCode?: TotpCode | null;
  passwordHistory?: VaultPasswordHistory[];
  collectionIds?: string[];
  revisionDate: string | null;
  creationDate: string | null;
  deletedDate: string | null;
}

export interface VaultItemSummary {
  id: string;
  name: string;
  cipherType: CipherType;
  folderId: string | null;
  favorite: boolean;
  reprompt: number | null;
  username: string | null;
  uris: VaultLoginUri[];
  hasTotp: boolean;
  score: number;
  domainMatched: boolean;
  matchedFields: MatchedField[];
}

export interface RepromptItemSummary {
  id: string;
  name: string;
  cipherType: CipherType;
  folderId: string | null;
  favorite: boolean;
  reprompt: number | null;
  username: string | null;
  uris: VaultLoginUri[];
  hasTotp: boolean;
  requiresReprompt: true;
}

export type ReleasedVaultItem = VaultItem | RepromptItemSummary;

export function isRepromptSummary(item: ReleasedVaultItem): item is RepromptItemSummary {
  return "requiresReprompt" in item && item.requiresReprompt === true;
}

export function requiresReprompt(item: { reprompt: number | null; requiresReprompt?: boolean }): boolean {
  return item.requiresReprompt === true || (item.reprompt ?? 0) !== 0;
}

export interface NewVaultLogin {
  username?: string | null;
  password?: string | null;
  totp?: string | null;
  uris?: Array<{ uri?: string | null; matchType?: number | null }>;
}

export interface NewVaultField {
  name?: string | null;
  fieldType: FieldType;
  value?: string | null;
  linkedId?: number | null;
}

export interface NewVaultItem {
  organizationId?: string | null;
  folderId?: string | null;
  cipherType?: CipherType;
  name: string;
  notes?: string | null;
  favorite?: boolean;
  reprompt?: number | null;
  fields?: NewVaultField[];
  login?: NewVaultLogin | null;
  secureNote?: VaultSecureNote | null;
  card?: Partial<VaultCard> | null;
  identity?: Partial<VaultIdentity> | null;
}

export interface UpdateVaultLogin {
  username?: string | null;
  password?: string | null;
  totp?: string | null;
  uris?: Array<{ uri?: string | null; matchType?: number | null }>;
  passwordRevisionDate?: string | null;
  fido2Credentials?: VaultFido2Credential[];
}

export interface UpdateVaultItem {
  id: string;
  name?: string;
  folderId?: string | null;
  notes?: string | null;
  favorite?: boolean;
  reprompt?: number | null;
  fields?: NewVaultField[];
  login?: UpdateVaultLogin | null;
  secureNote?: VaultSecureNote | null;
  card?: Partial<VaultCard> | null;
  identity?: Partial<VaultIdentity> | null;
  revisionDate?: string | null;
}

export interface VaultFolder {
  id: string;
  name: string;
  creationDate: string | null;
  revisionDate: string | null;
}

export interface VaultStatus {
  status: VaultLockState;
  transport: ActiveVaultTransport;
  nativeAvailable: boolean;
  email: string | null;
  baseUrl: string | null;
  canUnlockWithBiometrics: boolean;
  lastSyncAt: string | null;
  version: string | null;
}

export interface SyncResult {
  ciphers: number;
  folders: number;
  collections: number;
  syncedAtMs: number;
  lastSyncAt: string | null;
}

export type KdfConfig =
  | { type: "pbkdf2"; iterations: number }
  | { type: "argon2id"; iterations: number; memoryMb: number; parallelism: number };

export interface TwoFactorChallenge {
  providers: number[];
  providerData: Record<string, unknown>;
  error: string | null;
  errorDescription: string | null;
  supportsTotp: boolean;
}

export type SignInResult =
  | { status: "unlocked"; vaultStatus: VaultStatus }
  | { status: "twoFactorRequired"; challenge: TwoFactorChallenge };

export type ApiKeyFieldSource = "customFieldHidden" | "customFieldText" | "notesPattern";

export interface ExtractedApiKeyField {
  name: string;
  value: string;
  maskedValue: string;
  source: ApiKeyFieldSource;
  isSecret: boolean;
}

export interface ApiKeyNote {
  itemId: string;
  name: string;
  fields: ExtractedApiKeyField[];
}

export interface NewApiKeyField {
  name: string;
  value: string;
  secret?: boolean;
}

export interface NewApiKeyNote {
  name: string;
  credential: string;
  credentialFieldName?: string | null;
  extraFields?: NewApiKeyField[];
  notes?: string | null;
  folderId?: string | null;
  favorite?: boolean;
}

export type PasswordStrength = "veryWeak" | "weak" | "fair" | "strong" | "veryStrong";

export type WeakPasswordReason =
  | "empty"
  | "tooShort"
  | "commonPassword"
  | "lowEntropy"
  | "repeatedOrSequential";

export interface PasswordAssessment {
  strength: PasswordStrength;
  score: number;
  reasons: WeakPasswordReason[];
  isWeak: boolean;
}

export interface WatchtowerItemRef {
  itemId: string;
  itemName: string;
  username: string | null;
}

export interface WeakPasswordFinding {
  itemId: string;
  itemName: string;
  username: string | null;
  assessment: PasswordAssessment;
}

export interface ReusedPasswordGroup {
  items: WatchtowerItemRef[];
}

export interface WatchtowerReport {
  totalLogins: number;
  weakPasswords: WeakPasswordFinding[];
  reusedPasswordGroups: ReusedPasswordGroup[];
  missingTwoFactor: WatchtowerItemRef[];
  reusedItemCount: number;
}

export interface CharClassRule {
  enabled: boolean;
  minCount?: number;
}

export interface PasswordOptions {
  length?: number;
  uppercase?: CharClassRule;
  lowercase?: CharClassRule;
  digits?: CharClassRule;
  symbols?: CharClassRule;
  excludeAmbiguous?: boolean;
}

export interface PassphraseOptions {
  wordCount?: number;
  separator?: string;
  capitalize?: boolean;
  includeNumber?: boolean;
}

export interface ExtensionSettings {
  transportPreference: VaultTransportPreference;
  serverUrl: string;
  lockTimeoutMinutes: number;
  clipboardClearSeconds: number;
  defaultUriMatchMode: UriMatchMode;
  autofillOnPageLoad: boolean;
  showInlineMenu: boolean;
  askToSaveLogins: boolean;
}

export const DEFAULT_SETTINGS: ExtensionSettings = {
  transportPreference: "auto",
  serverUrl: "https://vault.bitwarden.com",
  lockTimeoutMinutes: 15,
  clipboardClearSeconds: 30,
  defaultUriMatchMode: "baseDomain",
  autofillOnPageLoad: false,
  showInlineMenu: true,
  askToSaveLogins: true,
};

export type VaultErrorCode =
  | "notSignedIn"
  | "locked"
  | "biometricsCancelled"
  | "biometricsUnavailable"
  | "authFailed"
  | "invalidRequest"
  | "forbidden"
  | "repromptRequired"
  | "notFound"
  | "networkError"
  | "syncInProgress"
  | "conflict"
  | "unsupported"
  | "nativeUnavailable"
  | "internalError";

export interface VaultErrorPayload {
  code: VaultErrorCode;
  message: string;
}

export class VaultError extends Error {
  readonly code: VaultErrorCode;

  constructor(code: VaultErrorCode, message: string, extraSecrets: readonly string[] = []) {
    super(redactSecrets(message, extraSecrets));
    this.name = "VaultError";
    this.code = code;
  }

  toPayload(): VaultErrorPayload {
    return { code: this.code, message: this.message };
  }
}

export interface PasskeySummary {
  itemId: string;
  itemName: string;
  username: string | null;
  credentialId: string;
  vaultCredentialId: string | null;
  rpId: string | null;
  rpName: string | null;
  userName: string | null;
  userDisplayName: string | null;
  creationDate: string | null;
  discoverable: boolean;
  credentialIndex: number;
}

export interface PasskeyListParams {
  rpId: string;
  allowCredentialIds?: string[];
}

export type UserVerificationPreference = "required" | "preferred" | "discouraged";

export interface PasskeyCreateParams {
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
  userVerification?: UserVerificationPreference;
  creationDate?: string | null;
  targetItemId?: string | null;
  itemName?: string | null;
  excludeCredentialIds?: string[];
}

export interface PasskeyCreateResult {
  itemId: string;
  itemName: string;
  id: string;
  rawId: string;
  clientDataJson: string;
  authenticatorData: string;
  attestationObject: string;
  publicKeySpki: string;
  algorithm: number;
  transports: string[];
}

export interface PasskeyAssertParams {
  itemId?: string | null;
  credentialId?: string | null;
  rpId: string;
  challenge?: string | null;
  origin?: string | null;
  crossOrigin?: boolean;
  clientDataJson?: string | null;
  clientDataHash?: string | null;
  userVerified?: boolean;
  userVerification?: UserVerificationPreference;
}

export interface PasskeyAssertResult {
  itemId: string;
  itemName: string;
  id: string;
  rawId: string;
  clientDataJson: string;
  authenticatorData: string;
  signature: string;
  userHandle: string | null;
  counterUpdated: boolean;
}
