import assert from "node:assert/strict";
import test from "node:test";
import type { VaultField, VaultItem } from "../src/shared/types.ts";
import { vaultItemSubtitle } from "../src/wasm/subtitle.ts";

function makeItem(overrides: Partial<VaultItem>): VaultItem {
  return {
    id: "i",
    organizationId: null,
    folderId: null,
    cipherType: "secureNote",
    name: "Item",
    notes: null,
    favorite: false,
    reprompt: null,
    fields: [],
    login: null,
    secureNote: { noteType: 0 },
    card: null,
    identity: null,
    revisionDate: null,
    creationDate: null,
    deletedDate: null,
    ...overrides,
  };
}

function field(fieldType: VaultField["fieldType"], value: string | null): VaultField {
  return { name: "f", fieldType, value, linkedId: null };
}

function login(username: string | null, uris: string[] = []) {
  return {
    username,
    password: "pw",
    totp: null,
    uris: uris.map((uri) => ({ uri, matchType: null })),
  };
}

test("a Secure Note with empty notes gives its first text custom field", () => {
  const item = makeItem({
    notes: "  \n ",
    fields: [field("hidden", "secret"), field("text", " key-id ")],
  });
  assert.equal(vaultItemSubtitle(item), "key-id");
});

test("a Secure Note whose only custom field is hidden gives null", () => {
  assert.equal(vaultItemSubtitle(makeItem({ fields: [field("hidden", "secret")] })), null);
});

test("a login with no username and no URI gives its notes' first non-empty line, else its first text field", () => {
  const base = { cipherType: "login", login: login(null), secureNote: null } as const;
  assert.equal(
    vaultItemSubtitle(makeItem({ ...base, notes: "\n\r\n  first line \nsecond" })),
    "first line",
  );
  assert.equal(
    vaultItemSubtitle(
      makeItem({ ...base, fields: [field("hidden", "x"), field("text", "from field")] }),
    ),
    "from field",
  );
});

test("a login prefers the username, then each URI as stored", () => {
  const withBoth = makeItem({
    cipherType: "login",
    login: login("octocat", ["https://github.com/login"]),
  });
  assert.equal(vaultItemSubtitle(withBoth), "octocat");
  const blankUser = makeItem({
    cipherType: "login",
    login: login("  ", ["", "https://github.com/login"]),
    notes: "note",
  });
  assert.equal(vaultItemSubtitle(blankUser), "https://github.com/login");
});

test("cards and identities use their own values first", () => {
  const card = makeItem({
    cipherType: "card",
    card: {
      cardholderName: null,
      brand: "Visa",
      number: null,
      expMonth: null,
      expYear: null,
      code: null,
    },
    notes: "n",
  });
  assert.equal(vaultItemSubtitle(card), "Visa");
  const identity = makeItem({
    cipherType: "identity",
    identity: {
      firstName: " Ada ",
      lastName: "Lovelace",
      email: "ada@example.com",
    } as VaultItem["identity"],
  });
  assert.equal(vaultItemSubtitle(identity), "Ada Lovelace");
  const emailOnly = makeItem({
    cipherType: "identity",
    identity: { firstName: null, lastName: " ", email: "ada@example.com" } as VaultItem["identity"],
  });
  assert.equal(vaultItemSubtitle(emailOnly), "ada@example.com");
});

test("unknown types give null, nothing usable gives null, an SSH key falls back to notes", () => {
  assert.equal(vaultItemSubtitle(makeItem({ cipherType: "other:9", notes: "x" })), null);
  assert.equal(vaultItemSubtitle(makeItem({})), null);
  assert.equal(vaultItemSubtitle(makeItem({ cipherType: "sshKey", notes: "key note" })), "key note");
});

test("a reprompt item never shows its notes or custom fields, only its kind's own values", () => {
  const note = makeItem({
    reprompt: 1,
    notes: "secret note line",
    fields: [field("text", "secret field")],
  });
  assert.equal(vaultItemSubtitle(note), null);
  const bareLogin = makeItem({
    cipherType: "login",
    login: login(null),
    secureNote: null,
    reprompt: 1,
    notes: "secret note line",
    fields: [field("text", "secret field")],
  });
  assert.equal(vaultItemSubtitle(bareLogin), null);
  const namedLogin = makeItem({
    cipherType: "login",
    login: login("octocat"),
    secureNote: null,
    reprompt: 1,
    notes: "secret note line",
  });
  assert.equal(vaultItemSubtitle(namedLogin), "octocat");
});
