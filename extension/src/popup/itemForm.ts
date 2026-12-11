import type { VaultItem } from "../shared/types.ts";
import { API_CREDENTIAL_EXPIRES_FIELD, API_CREDENTIAL_MARKER_FIELD } from "./format.ts";
import type {
  ItemFormDraft,
  ItemFormFieldDraft,
  ItemFormMode,
  SaveVaultItemInput,
} from "./types.ts";

export function apiCredentialExpiryFieldIndex(
  fields: ReadonlyArray<{ name: string | null; fieldType: string }>,
): number {
  return fields.findIndex(
    (field) =>
      field.fieldType === "text" &&
      field.name?.toLowerCase() === API_CREDENTIAL_EXPIRES_FIELD.toLowerCase(),
  );
}

export function isCredentialDate(value: string): boolean {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!match) {
    return false;
  }
  const [year, month, day] = [Number(match[1]), Number(match[2]), Number(match[3])];
  const parsed = new Date(Date.UTC(year, month - 1, day));
  return (
    parsed.getUTCFullYear() === year &&
    parsed.getUTCMonth() === month - 1 &&
    parsed.getUTCDate() === day
  );
}

export type ExpiryApplication =
  | { ok: true; fields: ItemFormFieldDraft[]; expiry: string | null }
  | { ok: false; message: string };

export function applyApiCredentialExpiry(
  fields: ItemFormFieldDraft[],
  expiryInput: string,
): ExpiryApplication {
  const duplicate = fields.some(
    (field) =>
      field.managed === undefined &&
      field.fieldType === "text" &&
      field.name.trim().toLowerCase() === API_CREDENTIAL_EXPIRES_FIELD.toLowerCase(),
  );
  if (duplicate) {
    return {
      ok: false,
      message: `A custom field named ${API_CREDENTIAL_EXPIRES_FIELD} is not allowed; use the Expires date`,
    };
  }
  const managedIndex = fields.findIndex((field) => field.managed === "expiry");
  if (managedIndex >= 0 && expiryInput === fields[managedIndex]?.value) {
    return { ok: true, fields, expiry: expiryInput.trim() || null };
  }
  const expiry = expiryInput.trim();
  if (expiry && !isCredentialDate(expiry)) {
    return { ok: false, message: "Expires must be a date as YYYY-MM-DD" };
  }
  if (managedIndex < 0) {
    return {
      ok: true,
      expiry: expiry || null,
      fields: expiry
        ? [
            ...fields,
            {
              name: API_CREDENTIAL_EXPIRES_FIELD,
              fieldType: "text",
              value: expiry,
              linkedId: null,
              managed: "expiry",
            },
          ]
        : fields,
    };
  }
  if (!expiry) {
    return { ok: true, expiry: null, fields: fields.filter((_, i) => i !== managedIndex) };
  }
  return {
    ok: true,
    expiry,
    fields: fields.map((field, i) => (i === managedIndex ? { ...field, value: expiry } : field)),
  };
}

function draftFields(editing: VaultItem | null, isApiCredential: boolean): ItemFormFieldDraft[] {
  const source = editing?.fields ?? [];
  const expiryIndex = isApiCredential ? apiCredentialExpiryFieldIndex(source) : -1;
  return source.map((f, index) => {
    const field: ItemFormFieldDraft = {
      name: f.name ?? "",
      fieldType: f.fieldType,
      value: f.value ?? "",
      linkedId: f.linkedId,
    };
    if (isApiCredential && f.fieldType === "text" && f.name === API_CREDENTIAL_MARKER_FIELD) {
      field.managed = "marker";
    } else if (index === expiryIndex) {
      field.managed = "expiry";
    }
    return field;
  });
}

export function createItemFormDraft(
  editing: VaultItem | null,
  mode: ItemFormMode,
  defaultUri: string,
): ItemFormDraft {
  const isApiCredential =
    mode === "createApiCredential" ||
    (editing?.cipherType === "login" && editing.isApiCredential === true);
  const fields = draftFields(editing, isApiCredential);
  return {
    cipherType:
      editing?.cipherType === "secureNote" || mode === "createSecureNote" ? "secureNote" : "login",
    isApiCredential,
    expiry: fields.find((f) => f.managed === "expiry")?.value ?? "",
    name: editing?.name ?? "",
    username: editing?.login?.username ?? "",
    password: editing?.login?.password ?? "",
    totp: editing?.login?.totp ?? "",
    urisText: editing?.login
      ? editing.login.uris
          .map((u) => u.uri ?? "")
          .filter(Boolean)
          .join("\n")
      : isApiCredential
        ? ""
        : defaultUri,
    notes: editing?.notes ?? "",
    favorite: editing?.favorite ?? false,
    folderId: editing?.folderId ?? null,
    fields,
  };
}

export function buildSaveVaultItemInput(
  draft: ItemFormDraft,
  editing: VaultItem | null,
  folderSelectAvailable: boolean,
): SaveVaultItemInput {
  const isEdit = editing !== null;
  return {
    mode: isEdit ? "edit" : "create",
    id: editing?.id,
    cipherType: draft.cipherType,
    isApiCredential: draft.isApiCredential === true,
    expiry: draft.expiry ?? "",
    name: draft.name,
    username: draft.username || null,
    password: draft.password || null,
    totp: draft.totp || null,
    uris: draft.urisText.split(/\r?\n/),
    notes: draft.notes || null,
    favorite: draft.favorite,
    folderId: folderSelectAvailable ? draft.folderId : isEdit ? undefined : null,
    fields: draft.fields,
  };
}
