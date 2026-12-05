import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import test from "node:test";
import { VaultError, type KdfConfig } from "../../src/shared/types.ts";
import { VaultwardenHttpClient, buildEndpointUrl, normalizeServerUrl } from "../../src/vault/httpClient.ts";
import { StandaloneVault } from "../../src/vault/standaloneVault.ts";
import {
  WasmClient,
  fromWasmVaultItem,
  toWasmVaultItem,
  type WireCipher,
} from "../../src/wasm/client.ts";
import { MemoryStorageArea, readBuiltWasmBytes } from "../testHelpers.ts";

const LOGIN_TOTP_SEED = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ";

function resolveServerUrl(): string {
  return process.env.RC_VW_URL ?? process.env.REAL_COFFEE_E2E_URL ?? "http://127.0.0.1:18080";
}

async function assertServerAlive(baseUrl: string): Promise<void> {
  const url = buildEndpointUrl(normalizeServerUrl(baseUrl), ["alive"]);
  const resp = await fetch(url);
  assert.equal(resp.status, 200, `Vaultwarden /alive check failed at ${url}`);
}

async function registerFreshUser(
  baseUrl: string,
  wasm: WasmClient,
  email: string,
  masterPassword: string,
  kdf: Extract<KdfConfig, { type: "pbkdf2" }>,
): Promise<void> {
  const normalizedBase = normalizeServerUrl(baseUrl);
  const proof = await wasm.deriveLoginProof({ email, masterPassword, kdf });

  const rawUserKey = new Uint8Array(64);
  globalThis.crypto.getRandomValues(rawUserKey);
  const userKeyB64 = Buffer.from(rawUserKey).toString("base64");
  rawUserKey.fill(0);

  const wrapped = await wasm.unlockWithKeys({
    userKey: userKeyB64,
    wrappingKey: proof.stretchedKey,
  });
  assert.ok(wrapped.wrappedUserKey, "wrappedUserKey missing during registration");

  const wrappedPrivKey = (
    await wasm.encryptNewItem({
      userKey: userKeyB64,
      item: { cipherType: 1, name: "e2e-rsa-private-key-placeholder" },
    })
  ).cipherRequest.name;

  const sendVerifUrl = buildEndpointUrl(normalizedBase, [
    "identity",
    "accounts",
    "register",
    "send-verification-email",
  ]);
  const verifResp = await fetch(sendVerifUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify({
      email,
      name: "Extension WASM E2E",
      receiveMarketingEmails: false,
    }),
  });
  const verifRaw = await verifResp.text();
  assert.equal(
    verifResp.ok,
    true,
    `send-verification-email failed (${verifResp.status}): ${verifRaw}`,
  );
  let verificationToken: string;
  try {
    const parsed = JSON.parse(verifRaw) as unknown;
    verificationToken = typeof parsed === "string" ? parsed : verifRaw.trim();
  } catch {
    verificationToken = verifRaw.trim().replace(/^"+|"+$/g, "");
  }
  assert.ok(verificationToken.length > 0, "empty verification token");

  const finishUrl = buildEndpointUrl(normalizedBase, [
    "identity",
    "accounts",
    "register",
    "finish",
  ]);
  const finishResp = await fetch(finishUrl, {
    method: "POST",
    headers: { "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify({
      email,
      name: "Extension WASM E2E",
      masterPasswordHash: proof.masterPasswordHash,
      masterPasswordHint: null,
      emailVerificationToken: verificationToken,
      userSymmetricKey: wrapped.wrappedUserKey,
      userAsymmetricKeys: {
        publicKey: "AAAA",
        encryptedPrivateKey: wrappedPrivKey,
      },
      kdf: 0,
      kdfIterations: kdf.iterations,
    }),
  });
  const finishBody = await finishResp.text();
  assert.equal(
    finishResp.ok,
    true,
    `register/finish failed (${finishResp.status}): ${finishBody}`,
  );
}

test("extension WASM + StandaloneVault + VaultwardenHttpClient live Vaultwarden E2E", async () => {
  const baseUrl = resolveServerUrl();
  await assertServerAlive(baseUrl);

  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const versionInfo = await wasm.version();
  assert.ok(versionInfo.version.length > 0);

  const email = `e2e-ext-wasm-${process.pid}-${Date.now()}-${randomUUID().slice(0, 8)}@example.com`;
  const masterPassword = "ExtWasm!E2E#Password2026";
  const kdf: Extract<KdfConfig, { type: "pbkdf2" }> = {
    type: "pbkdf2",
    iterations: 600_000,
  };

  await registerFreshUser(baseUrl, wasm, email, masterPassword, kdf);

  const http = new VaultwardenHttpClient(baseUrl);
  const preloginKdf = await http.prelogin(email);
  assert.deepEqual(preloginKdf, kdf);

  const primaryLocal = new MemoryStorageArea();
  const primarySession = new MemoryStorageArea();
  const vault = new StandaloneVault({
    wasm,
    localStorage: primaryLocal,
    sessionStorage: primarySession,
  });

  const signInRes = await vault.signIn({
    baseUrl,
    email,
    masterPassword,
  });
  assert.equal(signInRes.status, "unlocked");
  assert.equal(signInRes.vaultStatus.status, "unlocked");
  assert.equal(signInRes.vaultStatus.email, email);

  const initialSync = await vault.sync();
  assert.equal(initialSync.ciphers, 0);
  assert.equal(initialSync.folders, 0);

  const createdLogin = await vault.createItem({
    cipherType: "login",
    name: "Example Cloud WASM",
    notes: "E2E_WASM_LOGIN_NOTE",
    favorite: true,
    fields: [
      { name: "Recovery PIN", fieldType: "hidden", value: "987654-PIN" },
      { name: "Environment", fieldType: "text", value: "production" },
    ],
    login: {
      username: "alice@example.org",
      password: "INITIAL_WASM_PASS_!23",
      totp: `otpauth://totp/ExampleCloud:alice@example.org?secret=${LOGIN_TOTP_SEED}&algorithm=SHA1&digits=6&period=30`,
      uris: [{ uri: "https://app.example.org/login", matchType: 0 }],
    },
  });
  assert.ok(createdLogin.id.length > 0);
  assert.equal(createdLogin.name, "Example Cloud WASM");
  assert.equal(createdLogin.login?.password, "INITIAL_WASM_PASS_!23");

  const createdApiKey = await vault.createApiKeyNote({
    name: "Anthropic WASM Key",
    credential: "sk-ant-wasm-e2e-secret-999",
    credentialFieldName: "API Key",
    extraFields: [
      { name: "signing_secret", value: "whsec_wasm_888", secret: true },
      { name: "org_id", value: "org_wasm_123", secret: false },
    ],
    notes: "E2E_WASM_API_KEY_NOTE",
    favorite: false,
  });
  assert.ok(createdApiKey.id.length > 0);
  assert.equal(createdApiKey.cipherType, "secureNote");

  const afterCreateSync = await vault.sync();
  assert.equal(afterCreateSync.ciphers, 2);

  const freshLocal = new MemoryStorageArea();
  const freshSession = new MemoryStorageArea();
  const freshVault = new StandaloneVault({
    wasm,
    localStorage: freshLocal,
    sessionStorage: freshSession,
  });

  const freshSignIn = await freshVault.signIn({
    baseUrl,
    email,
    masterPassword,
  });
  assert.equal(freshSignIn.status, "unlocked");

  const freshSync = await freshVault.sync();
  assert.equal(freshSync.ciphers, 2);

  const loadedLogin = await freshVault.getItem(createdLogin.id);
  assert.equal(loadedLogin.name, "Example Cloud WASM");
  assert.equal(loadedLogin.favorite, true);
  assert.equal(loadedLogin.notes, "E2E_WASM_LOGIN_NOTE");
  assert.equal(loadedLogin.fields.length, 2);
  assert.equal(loadedLogin.fields[0]?.name, "Recovery PIN");
  assert.equal(loadedLogin.fields[0]?.fieldType, "hidden");
  assert.equal(loadedLogin.fields[0]?.value, "987654-PIN");
  assert.equal(loadedLogin.fields[1]?.name, "Environment");
  assert.equal(loadedLogin.fields[1]?.fieldType, "text");
  assert.equal(loadedLogin.fields[1]?.value, "production");
  assert.equal(loadedLogin.login?.username, "alice@example.org");
  assert.equal(loadedLogin.login?.password, "INITIAL_WASM_PASS_!23");
  assert.equal(loadedLogin.login?.uris[0]?.uri, "https://app.example.org/login");
  assert.equal(loadedLogin.totpCode?.code.length, 6);

  const matched = await freshVault.listItemsForUri("https://sub.example.org/callback");
  assert.equal(matched.length, 1);
  assert.equal(matched[0]?.id, createdLogin.id);

  const searchHits = await freshVault.searchItems("Anthropic");
  assert.equal(searchHits.length, 1);
  assert.equal(searchHits[0]?.id, createdApiKey.id);

  const loadedApi = await freshVault.getItem(createdApiKey.id);
  assert.equal(loadedApi.notes, "E2E_WASM_API_KEY_NOTE");
  assert.equal(await freshVault.isApiKeyNote(loadedApi), true);
  const extractedApi = await freshVault.extractApiKeyNote(loadedApi);
  assert.ok(extractedApi, "expected extracted API key note");
  assert.equal(extractedApi.name, "Anthropic WASM Key");
  assert.equal(extractedApi.fields.length, 3);
  assert.equal(extractedApi.fields[0]?.name, "API Key");
  assert.equal(extractedApi.fields[0]?.value, "sk-ant-wasm-e2e-secret-999");
  assert.equal(extractedApi.fields[1]?.name, "signing_secret");
  assert.equal(extractedApi.fields[1]?.value, "whsec_wasm_888");
  assert.equal(extractedApi.fields[2]?.name, "org_id");
  assert.equal(extractedApi.fields[2]?.value, "org_wasm_123");

  const apiNotes = await freshVault.listApiKeyNotes();
  assert.equal(apiNotes.length, 1);
  assert.equal(apiNotes[0]?.itemId, createdApiKey.id);

  const directProof = await wasm.deriveLoginProof({ email, masterPassword, kdf });
  const directLogin = await http.login({
    email,
    masterPasswordHash: directProof.masterPasswordHash,
    deviceIdentifier: randomUUID(),
    deviceName: "e2e-wire-verifier",
  });
  assert.equal(directLogin.kind, "authenticated");
  const accessToken = directLogin.session.accessToken;
  const directSyncBefore = await http.sync(accessToken);
  const wireLoginBefore = directSyncBefore.ciphers?.find((c) => c.id === createdLogin.id);
  assert.ok(wireLoginBefore, "live sync missing login wire cipher");
  assert.equal(wireLoginBefore.object, "cipherDetails");
  const directUnlocked = await wasm.unlockWithKeys({
    stretchedKey: directProof.stretchedKey,
    protectedKey: directLogin.session.encryptedUserKey ?? directSyncBefore.profile?.key ?? "",
  });
  const decryptedWireBefore = await wasm.decryptSyncPayload({
    state: directUnlocked.state,
    sync: { object: "sync", ciphers: [wireLoginBefore] },
  });
  const decryptedItemBefore = fromWasmVaultItem(decryptedWireBefore.items[0]!);

  const wireWithUnknown: WireCipher = {
    ...wireLoginBefore,
    futureServerField: { nested: "kept-across-wasm" },
    login: {
      ...(wireLoginBefore.login ?? {}),
      futureLoginField: "kept-login-field",
    },
  };
  const encryptedUpdatePreview = await wasm.encryptUpdateItem({
    state: directUnlocked.state,
    existingCipher: wireWithUnknown,
    item: toWasmVaultItem({
      ...decryptedItemBefore,
      login: {
        ...decryptedItemBefore.login!,
        password: "ROTATED_WASM_PASS_456!",
      },
    }),
    nowUnixSecs: Math.floor(Date.now() / 1000),
  });
  assert.deepEqual(encryptedUpdatePreview.cipherRequest.futureServerField, {
    nested: "kept-across-wasm",
  });
  assert.equal(
    (encryptedUpdatePreview.cipherRequest.login as Record<string, unknown> | undefined)
      ?.futureLoginField,
    "kept-login-field",
  );

  const updated = await freshVault.updateItem({
    id: createdLogin.id,
    login: { password: "ROTATED_WASM_PASS_456!" },
  });
  assert.equal(updated.login?.password, "ROTATED_WASM_PASS_456!");
  assert.ok(updated.login?.passwordRevisionDate);
  assert.equal(
    updated.passwordHistory?.some((entry) => entry.password === "INITIAL_WASM_PASS_!23"),
    true,
  );

  await freshVault.sync();
  const syncedAfterUpdate = await freshVault.getItem(createdLogin.id);
  assert.equal(syncedAfterUpdate.login?.password, "ROTATED_WASM_PASS_456!");
  assert.equal(
    syncedAfterUpdate.passwordHistory?.some((entry) => entry.password === "INITIAL_WASM_PASS_!23"),
    true,
  );

  const directSyncAfter = await http.sync(accessToken);
  const wireLoginAfter = directSyncAfter.ciphers?.find((c) => c.id === createdLogin.id);
  assert.ok(wireLoginAfter, "live sync after update missing login wire cipher");
  assert.equal(wireLoginAfter.object, "cipherDetails");
  if ("organizationUseTotp" in wireLoginBefore) {
    assert.equal(wireLoginAfter.organizationUseTotp, wireLoginBefore.organizationUseTotp);
  }
  if ("edit" in wireLoginBefore) {
    assert.equal(wireLoginAfter.edit, wireLoginBefore.edit);
  }
  if ("viewPassword" in wireLoginBefore) {
    assert.equal(wireLoginAfter.viewPassword, wireLoginBefore.viewPassword);
  }

  const lockedStatus = await freshVault.lock();
  assert.equal(lockedStatus.status, "locked");
  assert.equal(freshSession.data.size, 0);

  await assert.rejects(
    () => freshVault.getItem(createdLogin.id),
    (err: unknown) => err instanceof VaultError && err.code === "locked",
  );

  const wrongUnlockCanary = "WRONG_MASTER_PASSWORD_CANARY_XYZ";
  await assert.rejects(
    () => freshVault.unlockWithPassword(wrongUnlockCanary),
    (err: unknown) =>
      err instanceof VaultError &&
      err.code === "authFailed" &&
      !err.message.includes(wrongUnlockCanary),
  );

  const unlockedStatus = await freshVault.unlockWithPassword(masterPassword);
  assert.equal(unlockedStatus.status, "unlocked");
  assert.ok(freshSession.data.size > 0);

  const afterUnlockLogin = await freshVault.getItem(createdLogin.id);
  assert.equal(afterUnlockLogin.login?.password, "ROTATED_WASM_PASS_456!");
  const afterUnlockApiNotes = await freshVault.listApiKeyNotes();
  assert.equal(afterUnlockApiNotes.length, 1);
  assert.equal(afterUnlockApiNotes[0]?.fields[0]?.value, "sk-ant-wasm-e2e-secret-999");

  const persistedLocalJson = JSON.stringify(Object.fromEntries(freshLocal.data.entries()));
  for (const secret of [
    masterPassword,
    "INITIAL_WASM_PASS_!23",
    "ROTATED_WASM_PASS_456!",
    "E2E_WASM_LOGIN_NOTE",
    "987654-PIN",
    "sk-ant-wasm-e2e-secret-999",
    "whsec_wasm_888",
    "E2E_WASM_API_KEY_NOTE",
    LOGIN_TOTP_SEED,
  ]) {
    assert.equal(
      persistedLocalJson.includes(secret),
      false,
      "plaintext secret leaked into persisted extension storage",
    );
  }

  const signedOut = await freshVault.signOut();
  assert.equal(signedOut.status, "signedOut");
  assert.equal(freshLocal.data.has("rc.standalone.account.v1"), false);
  assert.equal(freshLocal.data.has("rc.standalone.cache.v1"), false);
  assert.equal(freshSession.data.size, 0);
});
