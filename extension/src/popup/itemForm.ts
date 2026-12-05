import type { VaultItem } from "../shared/types.ts";
import type { ItemFormDraft, ItemFormMode, SaveVaultItemInput } from "./types.ts";

export function createItemFormDraft(
  editing: VaultItem | null,
  mode: ItemFormMode,
  defaultUri: string,
): ItemFormDraft {
  return {
    cipherType:
      editing?.cipherType === "secureNote" || mode === "createSecureNote" ? "secureNote" : "login",
    name: editing?.name ?? "",
    username: editing?.login?.username ?? "",
    password: editing?.login?.password ?? "",
    totp: editing?.login?.totp ?? "",
    urisText: editing?.login
      ? editing.login.uris
          .map((u) => u.uri ?? "")
          .filter(Boolean)
          .join("\n")
      : defaultUri,
    notes: editing?.notes ?? "",
    favorite: editing?.favorite ?? false,
    folderId: editing?.folderId ?? null,
    fields:
      editing?.fields.map((f) => ({
        name: f.name ?? "",
        fieldType: f.fieldType,
        value: f.value ?? "",
        linkedId: f.linkedId,
      })) ?? [],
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
