import type {
  ContentScriptPushMessage,
  RuntimeRequest,
  RuntimeResponse,
  RuntimeResponseFor,
} from "../../src/shared/messages.ts";
import {
  DEFAULT_SETTINGS,
  type ApiKeyNote,
  type ExtensionSettings,
  type TotpCode,
  type VaultFolder,
  type VaultItem,
  type VaultItemSummary,
  type VaultStatus,
  type WatchtowerReport,
} from "../../src/shared/types.ts";
import type { TabFrame } from "../../src/shared/frames.ts";
import type { PopupEnvironment, PopupPreferences } from "../../src/popup/types.ts";

export interface MockEnvConfig {
  status: VaultStatus;
  settings?: Partial<ExtensionSettings>;
  preferences?: Partial<PopupPreferences>;
  extensionId?: string;
  activeTab?: { id: number | null; url: string | null; title: string | null };
  matches?: VaultItemSummary[];
  frames?: TabFrame[];
  items?: VaultItem[];
  folders?: VaultFolder[];
  foldersUnsupported?: boolean;
  apiKeyNotes?: ApiKeyNote[];
  apiKeyListUnsupported?: boolean;
  watchtowerReport?: WatchtowerReport;
  watchtowerUnsupported?: boolean;
  onMessage?: (
    request: RuntimeRequest,
  ) => Promise<RuntimeResponse | undefined> | RuntimeResponse | undefined;
}

export interface RecordedCalls {
  runtimeRequests: RuntimeRequest[];
  tabMessages: Array<{ tabId: number; frameId: number; message: ContentScriptPushMessage }>;
  savedPreferences: PopupPreferences[];
}

export function makeSummary(item: VaultItem, domainMatched = false): VaultItemSummary {
  return {
    id: item.id,
    name: item.name,
    cipherType: item.cipherType,
    folderId: item.folderId,
    favorite: item.favorite,
    reprompt: item.reprompt,
    username: item.login?.username ?? null,
    uris: item.login?.uris ?? [],
    hasTotp: Boolean(item.login?.totp),
    score: domainMatched ? 1000 : 100,
    domainMatched,
    matchedFields: domainMatched ? ["domainContext"] : ["name"],
  };
}

export function createMockPopupEnv(config: MockEnvConfig): {
  env: PopupEnvironment;
  calls: RecordedCalls;
  setStatus: (next: VaultStatus) => void;
  setNowMs: (next: number) => void;
} {
  let status: VaultStatus = structuredClone(config.status);
  let settings: ExtensionSettings = { ...DEFAULT_SETTINGS, ...config.settings };
  let preferences: PopupPreferences = {
    autoCopyTotp: config.preferences?.autoCopyTotp ?? false,
  };
  let now = 1_700_000_000_000;
  const items = new Map<string, VaultItem>(
    (config.items ?? []).map((item) => [item.id, structuredClone(item)]),
  );
  const folders = [...(config.folders ?? [])];
  const calls: RecordedCalls = {
    runtimeRequests: [],
    tabMessages: [],
    savedPreferences: [],
  };

  let totpCounter = 1;

  const env: PopupEnvironment = {
    async sendRuntimeMessage<K extends RuntimeRequest["type"]>(
      request: Extract<RuntimeRequest, { type: K }>,
    ): Promise<RuntimeResponseFor<K>> {
      const req = request as RuntimeRequest;
      calls.runtimeRequests.push(req);
      if (config.onMessage) {
        const custom = await config.onMessage(req);
        if (custom !== undefined) {
          return custom as RuntimeResponseFor<K>;
        }
      }

      switch (req.type) {
        case "vault:getStatus":
          return { ok: true, result: structuredClone(status) } as RuntimeResponseFor<K>;
        case "vault:getSettings":
          return { ok: true, result: structuredClone(settings) } as RuntimeResponseFor<K>;
        case "vault:updateSettings":
          settings = { ...settings, ...req.settings };
          return { ok: true, result: structuredClone(settings) } as RuntimeResponseFor<K>;
        case "vault:lock":
          status = { ...status, status: "locked" };
          return { ok: true, result: structuredClone(status) } as RuntimeResponseFor<K>;
        case "vault:signOut":
          status = { ...status, status: "signedOut", email: null };
          return { ok: true, result: structuredClone(status) } as RuntimeResponseFor<K>;
        case "vault:sync":
          status = { ...status, lastSyncAt: "2026-12-05T10:00:00Z" };
          return {
            ok: true,
            result: {
              ciphers: items.size,
              folders: folders.length,
              collections: 0,
              syncedAtMs: now,
              lastSyncAt: status.lastSyncAt,
            },
          } as RuntimeResponseFor<K>;
        case "vault:unlockWithBiometrics":
          status = { ...status, status: "unlocked" };
          return { ok: true, result: structuredClone(status) } as RuntimeResponseFor<K>;
        case "vault:unlockWithPassword":
          status = { ...status, status: "unlocked" };
          return { ok: true, result: structuredClone(status) } as RuntimeResponseFor<K>;
        case "vault:listItemsForUri":
          return {
            ok: true,
            result: { items: structuredClone(config.matches ?? []) },
          } as RuntimeResponseFor<K>;
        case "vault:searchItems": {
          const q = req.query.trim().toLowerCase();
          const all = Array.from(items.values())
            .filter((item) => {
              if (!q) {
                return true;
              }
              return (
                item.name.toLowerCase().includes(q) ||
                (item.login?.username ?? "").toLowerCase().includes(q) ||
                (item.notes ?? "").toLowerCase().includes(q)
              );
            })
            .map((item) => makeSummary(item));
          return { ok: true, result: { items: all } } as RuntimeResponseFor<K>;
        }
        case "vault:getItem": {
          const found = items.get(req.id);
          if (!found) {
            return {
              ok: false,
              error: { code: "notFound", message: "Item not found" },
            } as RuntimeResponseFor<K>;
          }
          return { ok: true, result: { item: structuredClone(found) } } as RuntimeResponseFor<K>;
        }
        case "vault:listFolders":
          if (config.foldersUnsupported) {
            return {
              ok: false,
              error: {
                code: "unsupported",
                message: "Folder listing is only supported in standalone mode",
              },
            } as RuntimeResponseFor<K>;
          }
          return {
            ok: true,
            result: { folders: structuredClone(folders) },
          } as RuntimeResponseFor<K>;
        case "vault:generateTotp": {
          const codeNum = String(100000 + totpCounter).slice(-6);
          totpCounter += 1;
          const totp: TotpCode = {
            code: codeNum,
            periodSeconds: 30,
            remainingSeconds: 20,
          };
          return { ok: true, result: totp } as RuntimeResponseFor<K>;
        }
        case "vault:createItem": {
          const id = `created-${items.size + 1}`;
          const created: VaultItem = {
            id,
            organizationId: req.item.organizationId ?? null,
            folderId: req.item.folderId ?? null,
            cipherType: req.item.cipherType ?? "login",
            name: req.item.name,
            notes: req.item.notes ?? null,
            favorite: req.item.favorite ?? false,
            reprompt: req.item.reprompt ?? null,
            fields: (req.item.fields ?? []).map((f) => ({
              name: f.name ?? null,
              fieldType: f.fieldType,
              value: f.value ?? null,
              linkedId: f.linkedId ?? null,
            })),
            login: req.item.login
              ? {
                  username: req.item.login.username ?? null,
                  password: req.item.login.password ?? null,
                  totp: req.item.login.totp ?? null,
                  uris: (req.item.login.uris ?? []).map((u) => ({
                    uri: u.uri ?? null,
                    matchType: u.matchType ?? null,
                  })),
                }
              : null,
            secureNote: req.item.secureNote ?? null,
            card: null,
            identity: null,
            revisionDate: "2026-12-05T10:00:00Z",
            creationDate: "2026-12-05T10:00:00Z",
            deletedDate: null,
          };
          items.set(id, created);
          return { ok: true, result: { item: structuredClone(created) } } as RuntimeResponseFor<K>;
        }
        case "vault:updateItem": {
          const prev = items.get(req.item.id);
          if (!prev) {
            return {
              ok: false,
              error: { code: "notFound", message: "Item not found" },
            } as RuntimeResponseFor<K>;
          }
          const updated: VaultItem = {
            ...prev,
            name: req.item.name ?? prev.name,
            folderId:
              req.item.folderId !== undefined ? req.item.folderId : prev.folderId,
            notes: req.item.notes !== undefined ? req.item.notes : prev.notes,
            favorite:
              req.item.favorite !== undefined ? req.item.favorite : prev.favorite,
            fields: req.item.fields
              ? req.item.fields.map((f) => ({
                  name: f.name ?? null,
                  fieldType: f.fieldType,
                  value: f.value ?? null,
                  linkedId: f.linkedId ?? null,
                }))
              : prev.fields,
            login: req.item.login
              ? {
                  username:
                    req.item.login.username !== undefined
                      ? req.item.login.username
                      : (prev.login?.username ?? null),
                  password:
                    req.item.login.password !== undefined
                      ? req.item.login.password
                      : (prev.login?.password ?? null),
                  totp:
                    req.item.login.totp !== undefined
                      ? req.item.login.totp
                      : (prev.login?.totp ?? null),
                  uris: req.item.login.uris
                    ? req.item.login.uris.map((u) => ({
                        uri: u.uri ?? null,
                        matchType: u.matchType ?? null,
                      }))
                    : (prev.login?.uris ?? []),
                }
              : prev.login,
          };
          items.set(updated.id, updated);
          return { ok: true, result: { item: structuredClone(updated) } } as RuntimeResponseFor<K>;
        }
        case "vault:createApiKeyNote": {
          const id = `apikey-${items.size + 1}`;
          const created: VaultItem = {
            id,
            organizationId: null,
            folderId: req.spec.folderId ?? null,
            cipherType: "secureNote",
            name: req.spec.name,
            notes: req.spec.notes ?? null,
            favorite: req.spec.favorite ?? false,
            reprompt: null,
            fields: [
              {
                name: req.spec.credentialFieldName ?? "API Key",
                fieldType: "hidden",
                value: req.spec.credential,
                linkedId: null,
              },
              ...(req.spec.extraFields ?? []).map((f) => ({
                name: f.name,
                fieldType: f.secret ? ("hidden" as const) : ("text" as const),
                value: f.value,
                linkedId: null,
              })),
            ],
            login: null,
            secureNote: { noteType: 0 },
            card: null,
            identity: null,
            revisionDate: "2026-12-05T10:00:00Z",
            creationDate: "2026-12-05T10:00:00Z",
            deletedDate: null,
          };
          items.set(id, created);
          return { ok: true, result: { item: structuredClone(created) } } as RuntimeResponseFor<K>;
        }
        case "vault:listApiKeyNotes":
          if (config.apiKeyListUnsupported) {
            return {
              ok: false,
              error: {
                code: "unsupported",
                message: "API key note listing is only supported in standalone mode",
              },
            } as RuntimeResponseFor<K>;
          }
          return {
            ok: true,
            result: { notes: structuredClone(config.apiKeyNotes ?? []) },
          } as RuntimeResponseFor<K>;
        case "vault:extractApiKeyNote": {
          const match = (config.apiKeyNotes ?? []).find((n) => n.itemId === req.item.id);
          if (match) {
            return {
              ok: true,
              result: { apiKeyNote: structuredClone(match) },
            } as RuntimeResponseFor<K>;
          }
          if (req.item.cipherType === "secureNote" && req.item.fields.length > 0) {
            return {
              ok: true,
              result: {
                apiKeyNote: {
                  itemId: req.item.id,
                  name: req.item.name,
                  fields: req.item.fields.map((f) => ({
                    name: f.name ?? "API Key",
                    value: f.value ?? "",
                    maskedValue: "sk_t••••6789",
                    source: f.fieldType === "hidden" ? "customFieldHidden" : "customFieldText",
                    isSecret: f.fieldType === "hidden",
                  })),
                },
              },
            } as RuntimeResponseFor<K>;
          }
          return { ok: true, result: { apiKeyNote: null } } as RuntimeResponseFor<K>;
        }
        case "vault:generatePassword":
          return {
            ok: true,
            result: { password: "Generated-Password-99!" },
          } as RuntimeResponseFor<K>;
        case "vault:generatePassphrase":
          return {
            ok: true,
            result: { passphrase: "correct-horse-battery-staple-coffee-9" },
          } as RuntimeResponseFor<K>;
        case "vault:analyzeVault":
          if (config.watchtowerUnsupported) {
            return {
              ok: false,
              error: {
                code: "unsupported",
                message: "Watchtower analysis is only supported in standalone mode",
              },
            } as RuntimeResponseFor<K>;
          }
          return {
            ok: true,
            result: {
              report: structuredClone(
                config.watchtowerReport ?? {
                  totalLogins: 0,
                  weakPasswords: [],
                  reusedPasswordGroups: [],
                  missingTwoFactor: [],
                  reusedItemCount: 0,
                },
              ),
            },
          } as RuntimeResponseFor<K>;
        case "clipboard:copy":
          return {
            ok: true,
            result: { copied: true, clearScheduled: req.isSensitive ?? true },
          } as RuntimeResponseFor<K>;
        default:
          return {
            ok: false,
            error: { code: "unsupported", message: `Unhandled mock request: ${req.type}` },
          } as RuntimeResponseFor<K>;
      }
    },
    async getActiveTab() {
      return config.activeTab ?? { id: 42, url: "https://github.com/login", title: "GitHub" };
    },
    async getTabFrames() {
      if (config.frames) {
        return structuredClone(config.frames);
      }
      const tab = config.activeTab ?? { id: 42, url: "https://github.com/login", title: "GitHub" };
      return tab.url ? [{ frameId: 0, parentFrameId: -1, url: tab.url }] : [];
    },
    async sendTabMessage(tabId, message, frameId) {
      calls.tabMessages.push({ tabId, frameId, message });
    },
    async loadPreferences() {
      return structuredClone(preferences);
    },
    async savePreferences(next) {
      preferences = structuredClone(next);
      calls.savedPreferences.push(structuredClone(next));
    },
    getExtensionId() {
      return config.extensionId ?? "abcdefghijklmnopqrstuvwxyzabcdef";
    },
    nowMs() {
      return now;
    },
  };

  return {
    env,
    calls,
    setStatus: (next) => {
      status = structuredClone(next);
    },
    setNowMs: (next) => {
      now = next;
    },
  };
}
