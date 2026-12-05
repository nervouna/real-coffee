import type { PopupController } from "../controller.ts";
import { filterVaultItems, formatUriHost, isWebUrl } from "../format.ts";
import type { VaultItem } from "../../shared/types.ts";
import type { ItemFormDraft, ItemFormFieldDraft, PopupState, VaultTypeFilter } from "../types.ts";
import { clearEl, createTotpWidget, el } from "./dom.ts";

const TYPE_FILTERS: Array<{ id: VaultTypeFilter; label: string }> = [
  { id: "all", label: "All" },
  { id: "login", label: "Login" },
  { id: "apiKey", label: "API-Key" },
  { id: "secureNote", label: "Secure Note" },
];

export function renderVaultView(state: PopupState, controller: PopupController): HTMLElement {
  if (state.itemFormMode === "createApiKey") {
    return renderQuickApiKeyForm(state, controller);
  }
  if (state.itemFormMode !== "none") {
    return renderItemForm(state, controller);
  }
  if (state.selectedItem) {
    return renderItemDetail(state, controller);
  }
  return renderVaultList(state, controller);
}

export function renderVaultItemsListInto(
  container: HTMLElement,
  state: PopupState,
  controller: PopupController,
): void {
  clearEl(container);
  const apiKeySet = new Set(state.apiKeyItemIds);
  const filtered = filterVaultItems(
    state.searchResults,
    state.typeFilter,
    state.folderFilter,
    apiKeySet,
  );

  if (state.searchLoading) {
    container.appendChild(el("p", { className: "muted", text: "Searching vault..." }));
    return;
  }

  if (filtered.length === 0) {
    container.appendChild(
      el("p", {
        className: "muted",
        text: state.searchQuery
          ? "No items match your search."
          : "No items in this view.",
      }),
    );
    return;
  }

  for (const item of filtered) {
    const typeLabel =
      item.cipherType === "login"
        ? "Login"
        : apiKeySet.has(item.id)
          ? "API-Key"
          : item.cipherType === "secureNote"
            ? "Note"
            : item.cipherType;

    const subtitle =
      item.username ??
      (item.uris[0]?.uri ? formatUriHost(item.uris[0].uri) : null) ??
      typeLabel;

    const row = el("button", {
      type: "button",
      className: "vault-row",
      onClick: () => void controller.openItemDetail(item.id),
    }, [
      el("div", { className: "vault-row-main" }, [
        el("span", {
          className: "vault-row-title",
          text: item.favorite ? `★ ${item.name}` : item.name,
        }),
        el("span", { className: "vault-row-sub", text: subtitle }),
      ]),
      el("span", { className: "chip", text: typeLabel }),
    ]);

    container.appendChild(row);
  }
}

function renderVaultList(state: PopupState, controller: PopupController): HTMLElement {
  const searchInput = el("input", {
    id: "vault-search-input",
    type: "search",
    className: "input",
    value: state.searchQuery,
    placeholder: "Search logins, API keys, notes...",
  });
  searchInput.addEventListener("input", () => {
    void controller.setSearchQuery(searchInput.value);
  });

  const toolbar = el("div", { className: "vault-toolbar" }, [
    searchInput,
    el("div", { className: "row-actions" }, [
      el("button", {
        type: "button",
        className: "btn btn-primary btn-sm",
        text: "+ Item",
        onClick: () => controller.openCreateItem("createLogin"),
      }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "+ API Key",
        onClick: () => controller.openCreateItem("createApiKey"),
      }),
    ]),
  ]);

  const filterRow = el(
    "div",
    { className: "filter-chips" },
    TYPE_FILTERS.map((f) =>
      el("button", {
        type: "button",
        className: state.typeFilter === f.id ? "chip-btn is-active" : "chip-btn",
        text: f.label,
        onClick: () => void controller.setTypeFilter(f.id),
      }),
    ),
  );

  const controls: HTMLElement[] = [toolbar, filterRow];

  if (!state.foldersUnsupported && state.folders.length > 0) {
    const folderSelect = el(
      "select",
      { id: "vault-folder-filter", className: "input input-sm" },
      [
        el("option", { value: "", text: "All Folders" }),
        ...state.folders.map((folder) => {
          const opt = el("option", { value: folder.id, text: folder.name });
          if (state.folderFilter === folder.id) {
            opt.selected = true;
          }
          return opt;
        }),
      ],
    );
    folderSelect.addEventListener("change", () => {
      controller.setFolderFilter(folderSelect.value || null);
    });
    controls.push(folderSelect);
  }

  const listContainer = el("div", {
    id: "vault-items-container",
    className: "vault-list",
  });
  renderVaultItemsListInto(listContainer, state, controller);

  return el("section", { className: "panel" }, [...controls, listContainer]);
}

function renderSecretRow(
  label: string,
  fieldKey: string,
  value: string,
  maskedFallback: string,
  state: PopupState,
  controller: PopupController,
  isSensitive = true,
): HTMLElement {
  const revealed = state.revealedSecrets.includes(fieldKey);
  const shownText = isSensitive && !revealed ? maskedFallback : value;

  const actions: HTMLElement[] = [];
  if (isSensitive) {
    actions.push(
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: revealed ? "Hide" : "Reveal",
        onClick: () => controller.toggleSecretReveal(fieldKey),
      }),
    );
  }
  actions.push(
    el("button", {
      type: "button",
      className: "btn btn-sm",
      text: "Copy",
      onClick: () => void controller.copySelectedItemSecret(value, label, isSensitive),
    }),
  );

  return el("div", { className: "detail-row" }, [
    el("div", { className: "detail-label", text: label }),
    el("div", { className: "detail-value-row" }, [
      el("code", { className: "detail-value mono", text: shownText }),
      el("div", { className: "detail-actions" }, actions),
    ]),
  ]);
}

function renderItemDetail(state: PopupState, controller: PopupController): HTMLElement {
  const item = state.selectedItem!;
  const apiView = state.selectedItemApiKey;
  const revealedSet = new Set(state.revealedSecrets);

  const head = el("div", { className: "section-header" }, [
    el("button", {
      type: "button",
      className: "btn btn-sm",
      text: "Back",
      onClick: () => controller.closeItemDetail(),
    }),
    el("div", { className: "row-actions" }, [
      item.cipherType === "login" && isWebUrl(state.activeTab.url)
        ? el("button", {
            type: "button",
            className: "btn btn-primary btn-sm",
            text: "Fill",
            onClick: () => void controller.fillItem(item.id),
          })
        : null,
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Edit",
        onClick: () => controller.openEditItem(item),
      }),
    ]),
  ]);

  const title = el("h2", {
    className: "panel-title",
    text: item.favorite ? `★ ${item.name}` : item.name,
  });

  const blocks: HTMLElement[] = [head, title];

  if (apiView) {
    blocks.push(el("span", { className: "chip", text: "API-Key Secure Note" }));
    if (apiView.providerBaseUrl) {
      blocks.push(
        renderSecretRow(
          "Provider / Base URL",
          "api:provider",
          apiView.providerBaseUrl,
          apiView.providerBaseUrl,
          state,
          controller,
          false,
        ),
      );
    }
    if (apiView.primarySecret) {
      blocks.push(
        renderSecretRow(
          apiView.primarySecret.name || "API Key",
          "api:primary",
          apiView.primarySecret.value,
          apiView.primarySecret.maskedValue || "••••••••••••",
          state,
          controller,
          true,
        ),
      );
    }
    if (apiView.header) {
      blocks.push(
        renderSecretRow(
          "Header",
          "api:header",
          apiView.header,
          apiView.header,
          state,
          controller,
          false,
        ),
      );
    }
    apiView.extraFields.forEach((field, idx) => {
      blocks.push(
        renderSecretRow(
          field.name,
          `api:extra:${idx}`,
          field.value,
          field.maskedValue || "••••••••",
          state,
          controller,
          field.isSecret,
        ),
      );
    });
  } else if (item.login) {
    if (item.login.username) {
      blocks.push(
        renderSecretRow(
          "Username",
          "login:username",
          item.login.username,
          item.login.username,
          state,
          controller,
          false,
        ),
      );
    }
    if (item.login.password) {
      blocks.push(
        renderSecretRow(
          "Password",
          "login:password",
          item.login.password,
          "••••••••••••",
          state,
          controller,
          true,
        ),
      );
    }
    if (item.login.totp && state.totpByItemId[item.id]) {
      blocks.push(
        el("div", { className: "detail-row" }, [
          el("div", { className: "detail-label", text: "Verification Code (TOTP)" }),
          createTotpWidget(state.totpByItemId[item.id]!, (id) => {
            void controller.copyItemTotp(id);
          }),
        ]),
      );
    }
    if (item.login.uris.length > 0) {
      blocks.push(
        el("div", { className: "detail-row" }, [
          el("div", { className: "detail-label", text: "URIs" }),
          el(
            "ul",
            { className: "uri-list" },
            item.login.uris
              .filter((u) => u.uri)
              .map((u) => el("li", { className: "mono", text: u.uri ?? "" })),
          ),
        ]),
      );
    }
  } else if (item.card) {
    if (item.card.cardholderName) {
      blocks.push(
        renderSecretRow("Cardholder", "card:holder", item.card.cardholderName, item.card.cardholderName, state, controller, false),
      );
    }
    if (item.card.number) {
      blocks.push(
        renderSecretRow("Card Number", "card:number", item.card.number, "•••• •••• ••••", state, controller, true),
      );
    }
    if (item.card.expMonth || item.card.expYear) {
      const exp = `${item.card.expMonth ?? "MM"}/${item.card.expYear ?? "YYYY"}`;
      blocks.push(renderSecretRow("Expiration", "card:exp", exp, exp, state, controller, false));
    }
    if (item.card.code) {
      blocks.push(
        renderSecretRow("Security Code", "card:code", item.card.code, "•••", state, controller, true),
      );
    }
  } else if (item.identity) {
    const fullName = [item.identity.firstName, item.identity.middleName, item.identity.lastName]
      .filter(Boolean)
      .join(" ");
    if (fullName) {
      blocks.push(renderSecretRow("Full Name", "id:name", fullName, fullName, state, controller, false));
    }
    if (item.identity.email) {
      blocks.push(renderSecretRow("Email", "id:email", item.identity.email, item.identity.email, state, controller, false));
    }
    if (item.identity.phone) {
      blocks.push(renderSecretRow("Phone", "id:phone", item.identity.phone, item.identity.phone, state, controller, false));
    }
    if (item.identity.username) {
      blocks.push(renderSecretRow("Username", "id:user", item.identity.username, item.identity.username, state, controller, false));
    }
  }

  if (!apiView && item.fields.length > 0) {
    item.fields.forEach((field, idx) => {
      const val = field.value ?? "";
      const isHidden = field.fieldType === "hidden";
      const key = `field:${idx}`;
      blocks.push(
        renderSecretRow(
          field.name ?? `Field ${idx + 1}`,
          key,
          val,
          revealedSet.has(key) ? val : "••••••••",
          state,
          controller,
          isHidden,
        ),
      );
    });
  }

  if (item.notes) {
    blocks.push(
      el("div", { className: "detail-row" }, [
        el("div", { className: "detail-label", text: "Notes" }),
        el("pre", { className: "notes-box", text: item.notes }),
        el("div", { className: "detail-actions" }, [
          el("button", {
            type: "button",
            className: "btn btn-sm",
            text: "Copy Notes",
            onClick: () => void controller.copySelectedItemSecret(item.notes ?? "", "notes", true),
          }),
        ]),
      ]),
    );
  }

  return el("section", { className: "panel" }, blocks);
}

function renderQuickApiKeyForm(state: PopupState, controller: PopupController): HTMLElement {
  const nameInput = el("input", {
    id: "apikey-name",
    type: "text",
    className: "input",
    placeholder: "e.g. OpenAI Production",
    attrs: { required: "true" },
  });
  const providerInput = el("input", {
    id: "apikey-provider",
    type: "text",
    className: "input",
    placeholder: "https://api.openai.com/v1",
  });
  const keyInput = el("input", {
    id: "apikey-secret",
    type: "password",
    className: "input mono",
    placeholder: "sk-...",
    attrs: { required: "true" },
  });
  const headerInput = el("input", {
    id: "apikey-header",
    type: "text",
    className: "input mono",
    placeholder: "Authorization: Bearer",
  });
  const notesInput = el("textarea", {
    id: "apikey-notes",
    className: "input textarea",
    placeholder: "Environment, scope, or rotation notes",
  });
  const favoriteCheck = el("input", {
    id: "apikey-favorite",
    type: "checkbox",
    checked: false,
  });

  const folderSelect =
    !state.foldersUnsupported && state.folders.length > 0
      ? el("select", { id: "apikey-folder", className: "input" }, [
          el("option", { value: "", text: "No Folder" }),
          ...state.folders.map((f) => el("option", { value: f.id, text: f.name })),
        ])
      : null;

  const form = el("form", { className: "form-stack" }, [
    el("div", { className: "section-header" }, [
      el("h2", { className: "panel-title", text: "New API-Key Note" }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Cancel",
        onClick: () => controller.cancelItemForm(),
      }),
    ]),
    el("label", { className: "field-label", text: "Name", attrs: { for: "apikey-name" } }),
    nameInput,
    el("label", {
      className: "field-label",
      text: "Provider / Base URL",
      attrs: { for: "apikey-provider" },
    }),
    providerInput,
    el("label", { className: "field-label", text: "API Key", attrs: { for: "apikey-secret" } }),
    keyInput,
    el("label", { className: "field-label", text: "Header", attrs: { for: "apikey-header" } }),
    headerInput,
    folderSelect
      ? el("label", { className: "field-label", text: "Folder", attrs: { for: "apikey-folder" } })
      : null,
    folderSelect,
    el("label", { className: "field-label", text: "Notes", attrs: { for: "apikey-notes" } }),
    notesInput,
    el("label", { className: "checkbox-row", attrs: { for: "apikey-favorite" } }, [
      favoriteCheck,
      el("span", { text: "Favorite" }),
    ]),
    el("button", {
      type: "submit",
      className: "btn btn-primary btn-block",
      text: state.busyAction === "createApiKey" ? "Saving..." : "Save API Key",
      disabled: state.busyAction === "createApiKey",
    }),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.saveQuickApiKey({
      name: nameInput.value,
      providerBaseUrl: providerInput.value,
      apiKey: keyInput.value,
      header: headerInput.value,
      notes: notesInput.value,
      favorite: favoriteCheck.checked,
      folderId: folderSelect?.value || null,
    });
  });

  return el("section", { className: "panel" }, [form]);
}

function createItemFormDraft(
  editing: VaultItem | null,
  mode: PopupState["itemFormMode"],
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

function fieldTypeLabel(fieldType: ItemFormFieldDraft["fieldType"]): string {
  switch (fieldType) {
    case "text":
      return "Text";
    case "hidden":
      return "Hidden";
    case "boolean":
      return "Boolean";
    case "linked":
      return "Linked";
    default:
      return "Other";
  }
}

function renderItemForm(state: PopupState, controller: PopupController): HTMLElement {
  const editing: VaultItem | null = state.editingItem;
  const isEdit = state.itemFormMode === "editItem" && editing !== null;
  const defaultUri =
    !isEdit && isWebUrl(state.activeTab.url) ? (state.activeTab.url ?? "") : "";
  const draft =
    controller.getItemFormDraft() ?? createItemFormDraft(editing, state.itemFormMode, defaultUri);
  controller.setItemFormDraft(draft);

  const nameInput = el("input", {
    id: "item-name",
    type: "text",
    className: "input",
    value: draft.name,
    placeholder: "Item name",
    attrs: { required: "true" },
  });
  nameInput.addEventListener("input", () => {
    draft.name = nameInput.value;
  });
  const usernameInput = el("input", {
    id: "item-username",
    type: "text",
    className: "input",
    value: draft.username,
    placeholder: "username or email",
  });
  usernameInput.addEventListener("input", () => {
    draft.username = usernameInput.value;
  });
  const passwordInput = el("input", {
    id: "item-password",
    type: "password",
    className: "input mono",
    value: draft.password,
    placeholder: "Password",
  });
  passwordInput.addEventListener("input", () => {
    draft.password = passwordInput.value;
  });
  const totpInput = el("input", {
    id: "item-totp",
    type: "text",
    className: "input mono",
    value: draft.totp,
    placeholder: "otpauth:// or Base32 secret",
  });
  totpInput.addEventListener("input", () => {
    draft.totp = totpInput.value;
  });
  const urisInput = el("textarea", {
    id: "item-uris",
    className: "input textarea",
    value: draft.urisText,
    placeholder: "https://example.com (one per line)",
  });
  urisInput.addEventListener("input", () => {
    draft.urisText = urisInput.value;
  });
  const notesInput = el("textarea", {
    id: "item-notes",
    className: "input textarea",
    value: draft.notes,
    placeholder: "Notes",
  });
  notesInput.addEventListener("input", () => {
    draft.notes = notesInput.value;
  });
  const favoriteCheck = el("input", {
    id: "item-favorite",
    type: "checkbox",
    checked: draft.favorite,
  });
  favoriteCheck.addEventListener("change", () => {
    draft.favorite = favoriteCheck.checked;
  });

  const folderSelect =
    !state.foldersUnsupported && state.folders.length > 0
      ? el("select", { id: "item-folder", className: "input" }, [
          el("option", { value: "", text: "No Folder" }),
          ...state.folders.map((f) => {
            const opt = el("option", { value: f.id, text: f.name });
            if (draft.folderId === f.id) {
              opt.selected = true;
            }
            return opt;
          }),
        ])
      : null;
  folderSelect?.addEventListener("change", () => {
    draft.folderId = folderSelect.value || null;
  });

  const customFields = draft.fields;
  const fieldsContainer = el("div", { className: "stack-sm" });
  function renderFieldRows(): void {
    clearEl(fieldsContainer);
    customFields.forEach((field, idx) => {
      const editableType = field.fieldType === "text" || field.fieldType === "hidden";
      const fName = el("input", {
        type: "text",
        className: "input input-sm",
        value: field.name,
        placeholder: "Field name",
      });
      fName.addEventListener("input", () => {
        field.name = fName.value;
      });
      const fType = el(
        "select",
        { className: "input input-sm", disabled: !editableType },
        editableType
          ? [
              el("option", { value: "text", text: "Text" }),
              el("option", { value: "hidden", text: "Hidden" }),
            ]
          : [el("option", { value: field.fieldType, text: fieldTypeLabel(field.fieldType) })],
      );
      fType.value = field.fieldType;
      let valueControl: HTMLInputElement;
      if (field.fieldType === "boolean") {
        const checkbox = el("input", {
          type: "checkbox",
          className: "input input-sm",
          checked: field.value === "true",
        });
        checkbox.addEventListener("change", () => {
          field.value = checkbox.checked ? "true" : "false";
        });
        valueControl = checkbox;
      } else {
        const textControl = el("input", {
          type: field.fieldType === "hidden" ? "password" : "text",
          className: "input input-sm",
          value: field.value,
          placeholder: "Value",
          disabled: !editableType,
        });
        textControl.addEventListener("input", () => {
          field.value = textControl.value;
        });
        valueControl = textControl;
      }
      fType.addEventListener("change", () => {
        field.fieldType = fType.value === "hidden" ? "hidden" : "text";
        valueControl.type = field.fieldType === "hidden" ? "password" : "text";
      });
      const removeBtn = el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Remove",
        onClick: () => {
          customFields.splice(idx, 1);
          renderFieldRows();
        },
      });
      fieldsContainer.appendChild(
        el("div", { className: "custom-field-row" }, [fName, fType, valueControl, removeBtn]),
      );
    });
  }
  renderFieldRows();

  const loginFieldsBox = el("div", { className: "form-stack" }, [
    el("label", { className: "field-label", text: "Username", attrs: { for: "item-username" } }),
    usernameInput,
    el("label", { className: "field-label", text: "Password", attrs: { for: "item-password" } }),
    el("div", { className: "inline-input-row" }, [
      passwordInput,
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Generate",
        onClick: () => {
          void controller.generatePasswordValue().then((generated) => {
            if (generated) {
              draft.password = generated;
              passwordInput.value = generated;
              passwordInput.type = "text";
            }
          });
        },
      }),
    ]),
    el("label", { className: "field-label", text: "TOTP Secret", attrs: { for: "item-totp" } }),
    totpInput,
    el("label", { className: "field-label", text: "URIs", attrs: { for: "item-uris" } }),
    urisInput,
  ]);

  const syncVisibility = (): void => {
    loginFieldsBox.style.display = draft.cipherType === "login" ? "flex" : "none";
  };
  syncVisibility();

  const typeSelect = !isEdit
    ? el("select", { id: "item-type", className: "input" }, [
        el("option", { value: "login", text: "Login" }),
        el("option", { value: "secureNote", text: "Secure Note" }),
      ])
    : null;

  if (typeSelect) {
    typeSelect.value = draft.cipherType;
    typeSelect.addEventListener("change", () => {
      draft.cipherType = typeSelect.value === "secureNote" ? "secureNote" : "login";
      syncVisibility();
    });
  }

  const form = el("form", { className: "form-stack" }, [
    el("div", { className: "section-header" }, [
      el("h2", {
        className: "panel-title",
        text: isEdit ? `Edit ${editing.name}` : "New Vault Item",
      }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "Cancel",
        onClick: () => controller.cancelItemForm(),
      }),
    ]),
    typeSelect
      ? el("label", { className: "field-label", text: "Item Type", attrs: { for: "item-type" } })
      : null,
    typeSelect,
    el("label", { className: "field-label", text: "Name", attrs: { for: "item-name" } }),
    nameInput,
    loginFieldsBox,
    folderSelect
      ? el("label", { className: "field-label", text: "Folder", attrs: { for: "item-folder" } })
      : null,
    folderSelect,
    el("label", { className: "field-label", text: "Notes", attrs: { for: "item-notes" } }),
    notesInput,
    el("div", { className: "section-header" }, [
      el("span", { className: "field-label", text: "Custom Fields" }),
      el("button", {
        type: "button",
        className: "btn btn-sm",
        text: "+ Add Field",
        onClick: () => {
          customFields.push({ name: "", fieldType: "text", value: "", linkedId: null });
          renderFieldRows();
        },
      }),
    ]),
    fieldsContainer,
    el("label", { className: "checkbox-row", attrs: { for: "item-favorite" } }, [
      favoriteCheck,
      el("span", { text: "Favorite" }),
    ]),
    el("button", {
      type: "submit",
      className: "btn btn-primary btn-block",
      text: state.busyAction === "saveItem" ? "Saving..." : isEdit ? "Save Changes" : "Create Item",
      disabled: state.busyAction === "saveItem",
    }),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.saveVaultItem({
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
      folderId: folderSelect ? draft.folderId : isEdit ? undefined : null,
      fields: customFields,
    });
  });

  return el("section", { className: "panel" }, [form]);
}
