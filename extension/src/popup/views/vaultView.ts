import type { PopupController } from "../controller.ts";
import {
  apiCredentialDetailFields,
  expiryDueText,
  filterVaultItems,
  isWebUrl,
  itemTypeLabel,
} from "../format.ts";
import type { VaultItem } from "../../shared/types.ts";
import { buildSaveVaultItemInput, createItemFormDraft } from "../itemForm.ts";
import type { CardConsent, ItemFormFieldDraft, PopupState, VaultTypeFilter } from "../types.ts";
import { requiresReprompt } from "../../shared/types.ts";
import { clearEl, createDetailTotp, el, icon, iconButton, initialOf } from "./dom.ts";

const TYPE_FILTERS: Array<{ id: VaultTypeFilter; label: string }> = [
  { id: "all", label: "All" },
  { id: "login", label: "Login" },
  { id: "secureNote", label: "Secure Note" },
  { id: "apiCredential", label: "API Credentials" },
];

export function renderCardConsent(prompt: CardConsent): HTMLElement {
  const approved = new Set<string>();
  const choices = prompt.origins.map((origin) => {
    const input = el("input", {
      type: "checkbox",
      className: "card-recipient",
      checked: false,
      onClick: (event) => {
        if (!event.isTrusted) {
          event.preventDefault();
          return;
        }
        if (input.checked) {
          approved.add(origin);
        } else {
          approved.delete(origin);
        }
      },
    });
    return el("label", { className: "card-choice" }, [
      input,
      el("span", { className: "card-origin mono", text: origin }),
    ]);
  });
  return el("section", { className: "panel" }, [
    el("h2", { className: "panel-title", text: "Where should this card be filled?" }),
    el("span", { className: "field-label", text: "Checkout page" }),
    el("span", { className: "card-origin mono", text: prompt.topOrigin }),
    el("p", { className: "muted", text: "Only select other sites you trust with your card details. This choice applies once." }),
    ...choices,
    el("div", { className: "row-btns" }, [
      el("button", {
        type: "button",
        className: "btn card-cancel",
        text: "Cancel",
        onClick: () => prompt.respond(null),
      }),
      el("button", {
        type: "button",
        className: "btn btn-primary card-confirm",
        text: "Fill",
        onClick: (event) => {
          if (event.isTrusted) {
            prompt.respond(new Set(approved));
          }
        },
      }),
    ]),
  ]);
}

export function renderVaultView(state: PopupState, controller: PopupController): HTMLElement {
  if (state.cardConsent) {
    return renderCardConsent(state.cardConsent);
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
  const filtered = filterVaultItems(
    state.searchResults,
    state.typeFilter,
    state.folderFilter,
  );

  if (state.searchLoading) {
    container.appendChild(el("p", { className: "muted empty", text: "Searching vault..." }));
    return;
  }

  if (filtered.length === 0) {
    container.appendChild(
      el("p", {
        className: "muted empty",
        text: state.searchQuery
          ? "No items match your search."
          : "No items in this view.",
      }),
    );
    return;
  }

  for (const item of filtered) {
    container.appendChild(
      el("button", {
        type: "button",
        className: "item compact item-btn",
        onClick: () => void controller.openItemDetail(item.id),
      }, [
        el("span", { className: "avatar", text: initialOf(item.name) }),
        el("div", { className: "meta" }, [
          el("div", { className: "name" }, [
            el("span", {
              className: "item-title",
              text: item.favorite ? `★ ${item.name}` : item.name,
            }),
            requiresReprompt(item) ? icon("lock") : null,
          ]),
          el("div", { className: "user", text: item.subtitle ?? "" }),
        ]),
        el("span", { className: "chip", text: itemTypeLabel(item) }),
        icon("chev"),
      ]),
    );
  }
}

const NEW_ITEM_ENTRIES: Array<{
  label: string;
  mode: "createLogin" | "createSecureNote" | "createApiCredential";
}> = [
  { label: "Login", mode: "createLogin" },
  { label: "Secure Note", mode: "createSecureNote" },
  { label: "API Credential", mode: "createApiCredential" },
];

function renderNewItemEntry(controller: PopupController): HTMLElement {
  const toggle = el("button", {
    type: "button",
    className: "btn btn-square",
    attrs: {
      "aria-haspopup": "menu",
      "aria-expanded": "false",
      "aria-label": "+ New",
      title: "+ New",
    },
  }, [icon("plus")]);
  const wrapper = el("div", { className: "new-item" }, [toggle]);
  let menu: HTMLElement | null = null;

  const close = (): void => {
    if (menu) {
      menu.remove();
      menu = null;
    }
    toggle.setAttribute("aria-expanded", "false");
  };

  const open = (): void => {
    const entries = NEW_ITEM_ENTRIES.map((entry) => {
      const button = el("button", {
        type: "button",
        className: "menu-item",
        text: entry.label,
        attrs: { role: "menuitem" },
        onClick: () => {
          close();
          controller.openCreateItem(entry.mode);
        },
      });
      button.addEventListener("keydown", (event) => {
        if (event.key === "Enter") {
          event.preventDefault();
          button.click();
        }
      });
      return button;
    });
    menu = el("div", { className: "new-item-menu", attrs: { role: "menu" } }, entries);
    wrapper.appendChild(menu);
    toggle.setAttribute("aria-expanded", "true");
    entries[0]?.focus();
  };

  toggle.addEventListener("click", () => {
    if (menu) {
      close();
    } else {
      open();
    }
  });
  wrapper.addEventListener("keydown", (event) => {
    if (event.key === "Escape" && menu) {
      event.preventDefault();
      event.stopPropagation();
      close();
      toggle.focus();
    }
  });
  return wrapper;
}

function renderFolderChip(state: PopupState, controller: PopupController): HTMLElement {
  const folderSelect = el(
    "select",
    { id: "vault-folder-filter", className: "chip-select-input" },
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
  return el("span", { className: "chip-select" }, [folderSelect, icon("down")]);
}

function renderVaultList(state: PopupState, controller: PopupController): HTMLElement {
  const searchInput = el("input", {
    id: "vault-search-input",
    type: "search",
    className: "input",
    attrs: { "aria-label": "Search vault" },
    value: state.searchQuery,
    placeholder: "Search logins, notes...",
  });
  searchInput.addEventListener("input", () => {
    void controller.setSearchQuery(searchInput.value);
  });

  const searchIcon = icon("search");
  searchIcon.classList.add("icon-lead");

  const toolbar = el("div", { className: "vault-toolbar" }, [
    el("div", { className: "input-wrap has-lead" }, [
      searchIcon,
      searchInput,
    ]),
    renderNewItemEntry(controller),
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

  if (!state.foldersUnsupported && state.folders.length > 0) {
    filterRow.appendChild(renderFolderChip(state, controller));
  }

  const listContainer = el("div", {
    id: "vault-items-container",
    className: "card list",
  });
  renderVaultItemsListInto(listContainer, state, controller);

  return el("section", { className: "vault-view" }, [toolbar, filterRow, listContainer]);
}

function renderSecretRow(
  label: string,
  fieldKey: string,
  value: string,
  maskedFallback: string,
  state: PopupState,
  controller: PopupController,
  isSensitive = true,
  extras: { note?: string | null; openUri?: string } = {},
): HTMLElement {
  const revealed = state.revealedSecrets.includes(fieldKey);
  const shownText = isSensitive && !revealed ? maskedFallback : value;

  const actions: HTMLElement[] = [];
  if (isSensitive) {
    actions.push(
      iconButton(revealed ? "Hide" : "Reveal", "eye", () => controller.toggleSecretReveal(fieldKey)),
    );
  }
  if (extras.openUri !== undefined && isWebUrl(extras.openUri)) {
    actions.push(
      el(
        "a",
        {
          className: "ib",
          attrs: {
            href: extras.openUri,
            target: "_blank",
            rel: "noopener noreferrer",
            "aria-label": "Open",
            title: "Open",
          },
        },
        [icon("ext")],
      ),
    );
  }
  actions.push(
    iconButton("Copy", "copy", () => void controller.copySelectedItemSecret(value, label, isSensitive)),
  );

  return el("div", { className: "drow" }, [
    el("div", { className: "meta" }, [
      el("div", { className: "k detail-label", text: label }),
      el("div", { className: isSensitive ? "v detail-value mono" : "v detail-value", text: shownText }),
      extras.note ? el("div", { className: "muted", text: extras.note }) : null,
    ]),
    ...actions,
  ]);
}

function renderApiCredentialRows(
  item: VaultItem,
  state: PopupState,
  controller: PopupController,
): HTMLElement[] {
  const rows: HTMLElement[] = [];
  const login = item.login;
  if (login?.password) {
    rows.push(
      renderSecretRow(
        "Credential",
        "login:password",
        login.password,
        "••••••••••••",
        state,
        controller,
        true,
      ),
    );
  }
  if (login?.username) {
    rows.push(
      renderSecretRow("Key ID", "login:username", login.username, login.username, state, controller, false),
    );
  }
  (login?.uris ?? []).forEach((entry, idx) => {
    if (entry.uri) {
      rows.push(
        renderSecretRow("Endpoint", `login:uri:${idx}`, entry.uri, entry.uri, state, controller, false, {
          openUri: entry.uri,
        }),
      );
    }
  });
  if (item.apiCredentialExpiry) {
    rows.push(
      renderSecretRow(
        "Expires",
        "api:expiry",
        item.apiCredentialExpiry,
        item.apiCredentialExpiry,
        state,
        controller,
        false,
        { note: expiryDueText(item.apiCredentialExpiry) },
      ),
    );
  }
  return rows;
}

function renderItemDetail(state: PopupState, controller: PopupController): HTMLElement {
  const item = state.selectedItem!;
  const isApiCredential = item.isApiCredential === true;
  const revealedSet = new Set(state.revealedSecrets);

  const folderName = state.folders.find((f) => f.id === item.folderId)?.name ?? null;
  const isCard = item.cipherType === "card";
  const canFill = !isApiCredential && isWebUrl(state.activeTab.url) &&
    (item.cipherType === "login" || (isCard && state.cardPage !== null));

  const head = el("div", { className: "dhead" }, [
    iconButton("Back", "back", () => controller.closeItemDetail()),
    el("span", { className: "avatar", text: initialOf(item.name) }),
    el("div", { className: "meta" }, [
      el("div", {
        className: "name detail-name",
        text: item.favorite ? `★ ${item.name}` : item.name,
      }),
      folderName ? el("div", { className: "user", text: folderName }) : null,
    ]),
    el(
      "button",
      {
        type: "button",
        className: "btn btn-sm",
        onClick: () => controller.openEditItem(item),
      },
      [icon("pencil"), "Edit"],
    ),
  ]);

  const rows: HTMLElement[] = [];

  if (isApiCredential) {
    rows.push(...renderApiCredentialRows(item, state, controller));
  } else if (item.login) {
    if (item.login.username) {
      rows.push(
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
      rows.push(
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
      rows.push(
        createDetailTotp("Verification Code (TOTP)", state.totpByItemId[item.id]!, (id) => {
          void controller.copyItemTotp(id);
        }),
      );
    }
    if (item.login.uris.length > 0) {
      rows.push(
        el("div", { className: "drow" }, [
          el("div", { className: "meta" }, [
            el("div", { className: "k detail-label", text: "URIs" }),
            ...item.login.uris
              .filter((u) => u.uri)
              .map((u) => el("div", { className: "v detail-value", text: u.uri ?? "" })),
          ]),
        ]),
      );
    }
  } else if (item.card) {
    if (item.card.cardholderName) {
      rows.push(
        renderSecretRow("Cardholder", "card:holder", item.card.cardholderName, item.card.cardholderName, state, controller, false),
      );
    }
    if (item.card.number) {
      rows.push(
        renderSecretRow("Card Number", "card:number", item.card.number, "•••• •••• ••••", state, controller, true),
      );
    }
    if (item.card.expMonth || item.card.expYear) {
      const exp = `${item.card.expMonth ?? "MM"}/${item.card.expYear ?? "YYYY"}`;
      rows.push(renderSecretRow("Expiration", "card:exp", exp, exp, state, controller, false));
    }
    if (item.card.code) {
      rows.push(
        renderSecretRow("Security Code", "card:code", item.card.code, "•••", state, controller, true),
      );
    }
  } else if (item.identity) {
    const fullName = [item.identity.firstName, item.identity.middleName, item.identity.lastName]
      .filter(Boolean)
      .join(" ");
    if (fullName) {
      rows.push(renderSecretRow("Full Name", "id:name", fullName, fullName, state, controller, false));
    }
    if (item.identity.email) {
      rows.push(renderSecretRow("Email", "id:email", item.identity.email, item.identity.email, state, controller, false));
    }
    if (item.identity.phone) {
      rows.push(renderSecretRow("Phone", "id:phone", item.identity.phone, item.identity.phone, state, controller, false));
    }
    if (item.identity.username) {
      rows.push(renderSecretRow("Username", "id:user", item.identity.username, item.identity.username, state, controller, false));
    }
  }

  const detailFields = apiCredentialDetailFields(item);
  if (detailFields.length > 0) {
    detailFields.forEach(({ field, index: idx }) => {
      const val = field.value ?? "";
      const isHidden = field.fieldType === "hidden";
      const key = `field:${idx}`;
      rows.push(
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

  const cards: HTMLElement[] = [];
  if (rows.length > 0) {
    cards.push(el("div", { className: "card" }, rows));
  }
  if (item.notes) {
    cards.push(
      el("div", { className: "card" }, [
        el("div", { className: "drow notes-row" }, [
          el("div", { className: "meta" }, [
            el("div", { className: "k detail-label", text: "Notes" }),
            el("pre", { className: "notes-box", text: item.notes }),
          ]),
          iconButton(
            "Copy Notes",
            "copy",
            () => void controller.copySelectedItemSecret(item.notes ?? "", "notes", true),
          ),
        ]),
      ]),
    );
  }

  return el("section", { className: "vault-view detail-view" }, [
    head,
    isApiCredential ? el("span", { className: "chip", text: itemTypeLabel(item) }) : null,
    ...cards,
    canFill
      ? el("button", {
          type: "button",
          className: "btn btn-primary btn-block detail-fill",
          text: "Fill",
          disabled: isCard && state.busyAction !== null,
          onClick: (event) => {
            if (!isCard || event.isTrusted) {
              void controller.fillItem(item.id);
            }
          },
        })
      : null,
  ]);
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

function formField(label: string, id: string, control: HTMLElement): HTMLElement {
  return el("div", { className: "field" }, [
    el("label", { className: "field-label", text: label, attrs: { for: id } }),
    control,
  ]);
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
    className: "switch",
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
      if (field.managed !== undefined) {
        return;
      }
      const editableType = field.fieldType === "text" || field.fieldType === "hidden";
      const fName = el("input", {
        id: `item-field-${idx}-name`,
        type: "text",
        className: "input",
        value: field.name,
        placeholder: "Field name",
      });
      fName.addEventListener("input", () => {
        field.name = fName.value;
      });
      const fType = el(
        "select",
        { id: `item-field-${idx}-type`, className: "input", disabled: !editableType },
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
          id: `item-field-${idx}-value`,
          type: "checkbox",
          className: "switch",
          checked: field.value === "true",
        });
        checkbox.addEventListener("change", () => {
          field.value = checkbox.checked ? "true" : "false";
        });
        valueControl = checkbox;
      } else {
        const textControl = el("input", {
          id: `item-field-${idx}-value`,
          type: field.fieldType === "hidden" ? "password" : "text",
          className: "input",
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
        el("div", { className: "custom-field-row" }, [
          formField("Name", `item-field-${idx}-name`, fName),
          formField("Type", `item-field-${idx}-type`, fType),
          formField("Value", `item-field-${idx}-value`, valueControl),
          removeBtn,
        ]),
      );
    });
  }
  renderFieldRows();

  const isApiCredential = draft.isApiCredential === true;
  const expiryInput = el("input", {
    id: "item-expiry",
    type: "text",
    className: "input mono",
    value: draft.expiry ?? "",
    placeholder: "YYYY-MM-DD",
  });
  expiryInput.addEventListener("input", () => {
    draft.expiry = expiryInput.value;
  });

  const loginFieldsBox = el("div", { className: "form-stack" }, [
    formField(isApiCredential ? "Key ID" : "Username", "item-username", usernameInput),
    formField(
      isApiCredential ? "Credential" : "Password",
      "item-password",
      el("div", { className: "input-wrap has-trail" }, [
        passwordInput,
        iconButton("Generate", "refresh", () => {
          void controller.generatePasswordValue().then((generated) => {
            if (generated) {
              draft.password = generated;
              passwordInput.value = generated;
              passwordInput.type = "text";
            }
          });
        }),
      ]),
    ),
    isApiCredential ? null : formField("TOTP Secret", "item-totp", totpInput),
    formField(isApiCredential ? "Endpoint" : "URIs", "item-uris", urisInput),
    isApiCredential ? formField("Expires", "item-expiry", expiryInput) : null,
  ]);

  loginFieldsBox.style.display = draft.cipherType === "login" ? "flex" : "none";

  const addFieldButton = el(
    "button",
    {
      type: "button",
      className: "btn btn-sm btn-ghost",
      attrs: { "aria-label": "+ Add Field", title: "+ Add Field" },
      onClick: () => {
        customFields.push({ name: "", fieldType: "text", value: "", linkedId: null });
        renderFieldRows();
      },
    },
    [icon("plus"), "Add Field"],
  );

  const form = el("form", { className: "vault-view" }, [
    el("h2", {
      className: "panel-title",
      text: isEdit ? `Edit ${editing.name}` : isApiCredential
        ? "New API Credential"
        : draft.cipherType === "secureNote"
          ? "New Secure Note"
          : "New Login",
    }),
    el("div", { className: "card form-card" }, [
      formField("Name", "item-name", nameInput),
      loginFieldsBox,
      folderSelect ? formField("Folder", "item-folder", folderSelect) : null,
    ]),
    el("div", { className: "card form-card" }, [
      formField("Notes", "item-notes", notesInput),
      el("label", { className: "section-header", attrs: { for: "item-favorite" } }, [
        el("span", { className: "field-label", text: "Favorite" }),
        favoriteCheck,
      ]),
    ]),
    el("div", { className: "card form-card" }, [
      el("div", { className: "section-header" }, [
        el("span", { className: "field-label", text: "Custom Fields" }),
        addFieldButton,
      ]),
      fieldsContainer,
    ]),
    el("div", { className: "row-btns" }, [
      el("button", {
        type: "button",
        className: "btn",
        text: "Cancel",
        onClick: () => controller.cancelItemForm(),
      }),
      el("button", {
        type: "submit",
        className: "btn btn-primary",
        text: state.busyAction === "saveItem" ? "Saving..." : isEdit ? "Save Changes" : "Create Item",
        disabled: state.busyAction === "saveItem",
      }),
    ]),
  ]);

  form.addEventListener("submit", (event) => {
    event.preventDefault();
    void controller.saveVaultItem(
      buildSaveVaultItemInput(draft, isEdit ? editing : null, folderSelect !== null),
    );
  });

  return form;
}
