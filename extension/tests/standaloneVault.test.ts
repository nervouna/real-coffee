import assert from "node:assert/strict";
import test from "node:test";
import { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { VaultError } from "../src/shared/types.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, MockAlarms, readBuiltWasmBytes } from "./testHelpers.ts";
import { unavailableNativeHost } from "./fakeNativeHost.ts";

test("StandaloneVault full lifecycle: prelogin, login, 2FA, sync, decrypt, match, TOTP, CRUD, lock, unlock, idle lock, sign-out", async () => {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();
  const alarms = new MockAlarms();
  const settingsStore = new SettingsStore(localStorage);

  const email = "Alice@Example.com";
  const masterPassword = "Correct-Horse-Battery-Staple!42";
  const kdf = { type: "pbkdf2" as const, iterations: 5000 };

  const proof = await wasm.deriveLoginProof({ email, masterPassword, kdf });
  const rawUserKeyBytes = new Uint8Array(64);
  for (let i = 0; i < 64; i += 1) {
    rawUserKeyBytes[i] = (i * 3 + 5) & 0xff;
  }
  const userKeyB64 = Buffer.from(rawUserKeyBytes).toString("base64");
  const wrappedForServer = await wasm.unlockWithKeys({
    userKey: userKeyB64,
    wrappingKey: proof.stretchedKey,
  });
  const protectedKey = wrappedForServer.wrappedUserKey!;

  const folderReq = { name: "Work" };
  const encryptedFolderName = (
    await wasm.encryptNewItem({
      userKey: userKeyB64,
      item: { cipherType: 1, name: folderReq.name },
    })
  ).cipherRequest.name;

  const initialCipherReq = (
    await wasm.encryptNewItem({
      userKey: userKeyB64,
      item: {
        cipherType: 1,
        folderId: "folder-1",
        name: "GitHub",
        notes: "initial note",
        favorite: true,
        login: {
          username: "octocat",
          password: "INITIAL_PW_123",
          totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
          uris: [{ uri: "https://github.com/login", matchType: 0 }],
        },
      },
    })
  ).cipherRequest;

  const encryptedNoteReq = (
    await wasm.encryptNewItem({
      userKey: userKeyB64,
      item: {
        cipherType: 2,
        name: "OpenAI",
        fields: [{ name: "token", fieldType: 1, value: "sk-proj-secret123456" }],
        secureNote: { noteType: 0 },
      },
    })
  ).cipherRequest;

  const ciphers: Array<Record<string, unknown>> = [
    {
      object: "cipher",
      id: "cipher-gh",
      folderId: initialCipherReq.folderId,
      type: initialCipherReq.type,
      name: initialCipherReq.name,
      notes: initialCipherReq.notes,
      favorite: initialCipherReq.favorite,
      login: {
        ...initialCipherReq.login,
        futureLoginField: "keep-login-extra",
      },
      revisionDate: "2026-05-01T00:00:00Z",
      creationDate: "2026-04-01T00:00:00Z",
      futureCipherField: { nested: 99 },
    },
    {
      object: "cipher",
      id: "cipher-note",
      folderId: null,
      type: encryptedNoteReq.type,
      name: encryptedNoteReq.name,
      notes: encryptedNoteReq.notes,
      favorite: encryptedNoteReq.favorite,
      fields: encryptedNoteReq.fields,
      secureNote: encryptedNoteReq.secureNote,
      revisionDate: "2026-05-01T00:00:00Z",
    },
  ];

  let forceExpiredAccessTokenOnce = false;
  let currentAccessToken = "access-tok-1";
  const createdBodies: Array<Record<string, unknown>> = [];
  const updatedBodies: Array<Record<string, unknown>> = [];

  const mockFetch: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
    const method = init?.method ?? "GET";
    const bodyText = typeof init?.body === "string" ? init.body : "";

    if (url === "https://vault.example.test/identity/accounts/prelogin" && method === "POST") {
      return new Response(
        JSON.stringify({ kdf: 0, kdfIterations: 5000, kdfMemory: null, kdfParallelism: null }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }

    if (url === "https://vault.example.test/identity/connect/token" && method === "POST") {
      const form = new URLSearchParams(bodyText);
      if (form.get("grant_type") === "refresh_token") {
        assert.equal(form.get("refresh_token"), "refresh-tok-1");
        currentAccessToken = "access-tok-2";
        return new Response(
          JSON.stringify({
            access_token: currentAccessToken,
            token_type: "Bearer",
            expires_in: 3600,
            refresh_token: "refresh-tok-2",
            Key: protectedKey,
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      }

      assert.equal(form.get("username"), "alice@example.com");
      assert.equal(form.get("password"), proof.masterPasswordHash);
      const tfToken = form.get("twoFactorToken");
      if (!tfToken) {
        return new Response(
          JSON.stringify({
            error: "invalid_grant",
            error_description: "Two factor required.",
            TwoFactorProviders: [0, 8],
            TwoFactorProviders2: { "0": null, "8": null },
          }),
          { status: 400, headers: { "Content-Type": "application/json" } },
        );
      }
      assert.equal(form.get("twoFactorProvider"), "0");
      assert.equal(tfToken, "654321");
      assert.equal(form.get("twoFactorRemember"), "1");
      return new Response(
        JSON.stringify({
          access_token: currentAccessToken,
          token_type: "Bearer",
          expires_in: 3600,
          refresh_token: "refresh-tok-1",
          Key: protectedKey,
          TwoFactorToken: "remember-device-tok-1",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }

    const headers = new Headers(init?.headers);
    const auth = headers.get("authorization");
    if (forceExpiredAccessTokenOnce && auth === "Bearer access-tok-1") {
      forceExpiredAccessTokenOnce = false;
      return new Response(JSON.stringify({ Message: "Expired" }), { status: 401 });
    }
    assert.equal(auth, `Bearer ${currentAccessToken}`);

    if (url === "https://vault.example.test/api/sync" && method === "GET") {
      return new Response(
        JSON.stringify({
          object: "sync",
          profile: {
            object: "profile",
            id: "user-1",
            email: "alice@example.com",
            kdf: 0,
            kdfIterations: 5000,
            key: protectedKey,
          },
          folders: [
            {
              object: "folder",
              id: "folder-1",
              name: encryptedFolderName,
            },
          ],
          collections: [],
          ciphers,
          futureTopLevel: "kept-top",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }

    if (url === "https://vault.example.test/api/ciphers" && method === "POST") {
      const bodyObj = JSON.parse(bodyText) as Record<string, unknown>;
      createdBodies.push(bodyObj);
      const created = {
        object: "cipher",
        id: "cipher-created",
        folderId: bodyObj.folderId ?? null,
        type: bodyObj.type,
        name: bodyObj.name,
        notes: bodyObj.notes ?? null,
        favorite: bodyObj.favorite ?? false,
        login: bodyObj.login ?? null,
        revisionDate: "2026-05-02T00:00:00Z",
        creationDate: "2026-05-02T00:00:00Z",
      };
      ciphers.push(created);
      return new Response(JSON.stringify(created), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }

    if (url === "https://vault.example.test/api/ciphers/cipher-gh" && method === "PUT") {
      const bodyObj = JSON.parse(bodyText) as Record<string, unknown>;
      updatedBodies.push(bodyObj);
      const updated = {
        ...ciphers[0],
        ...bodyObj,
        id: "cipher-gh",
        revisionDate: "2026-05-03T00:00:00Z",
      };
      ciphers[0] = updated;
      return new Response(JSON.stringify(updated), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }

    if (url === "http://127.0.0.1:8080/api/ciphers" && method === "POST") {
      const bodyObj = JSON.parse(bodyText) as Record<string, unknown>;
      return new Response(
        JSON.stringify({
          object: "cipher",
          id: "cf-api-1",
          folderId: bodyObj.folderId ?? null,
          type: bodyObj.type,
          name: bodyObj.name,
          notes: bodyObj.notes ?? null,
          favorite: bodyObj.favorite ?? false,
          fields: bodyObj.fields ?? null,
          secureNote: bodyObj.secureNote ?? null,
          revisionDate: "2026-05-03T00:00:00Z",
        }),
        { status: 200 },
      );
    }
    return new Response("Not found", { status: 404 });
  };

  let clockMs = 1770000000000;
  const vault = new StandaloneVault({
    wasm,
    localStorage,
    sessionStorage,
    fetchImpl: mockFetch,
    nowMs: () => clockMs,
  });

  await assert.rejects(
    () =>
      vault.signIn({
        baseUrl: "http://vault.example.test",
        email,
        masterPassword,
      }),
    (err: unknown) => err instanceof VaultError && err.code === "invalidRequest",
  );

  const twoFaResult = await vault.signIn({
    baseUrl: "https://vault.example.test",
    email,
    masterPassword,
  });
  assert.equal(twoFaResult.status, "twoFactorRequired");
  if (twoFaResult.status === "twoFactorRequired") {
    assert.equal(twoFaResult.challenge.supportsTotp, true);
    assert.deepEqual(twoFaResult.challenge.providers, [0, 8]);
  }

  const loginResult = await vault.signIn({
    baseUrl: "https://vault.example.test",
    email,
    masterPassword,
    twoFactor: { provider: 0, token: "654321", remember: true },
  });
  assert.equal(loginResult.status, "unlocked");

  const localSerialized = JSON.stringify(Object.fromEntries(localStorage.data.entries()));
  assert.equal(localSerialized.includes(masterPassword), false);
  assert.equal(localSerialized.includes(userKeyB64), false);
  assert.equal(localSerialized.includes("access-tok-1"), false);
  assert.equal(localSerialized.includes("refresh-tok-1"), false);

  const sessionSerialized = JSON.stringify(Object.fromEntries(sessionStorage.data.entries()));
  assert.equal(sessionSerialized.includes(masterPassword), false);
  assert.equal(sessionSerialized.split(userKeyB64).length - 1, 1);

  const syncSummary = await vault.sync();
  assert.equal(syncSummary.ciphers, 2);
  assert.equal(syncSummary.folders, 1);

  const localAfterSync = JSON.stringify(Object.fromEntries(localStorage.data.entries()));
  assert.equal(localAfterSync.includes("INITIAL_PW_123"), false);
  assert.equal(localAfterSync.includes("sk-proj-secret123456"), false);

  const folders = await vault.listFolders();
  assert.equal(folders.length, 1);
  assert.equal(folders[0]?.name, "Work");

  const matched = await vault.listItemsForUri("https://gist.github.com/octocat");
  assert.equal(matched.length, 1);
  assert.equal(matched[0]?.id, "cipher-gh");
  assert.equal(matched[0]?.domainMatched, true);
  assert.equal(matched[0]?.hasTotp, true);

  const detail = await vault.getItem("cipher-gh", { recordUsage: true });
  assert.equal(detail.login?.password, "INITIAL_PW_123");
  assert.equal(detail.totpCode?.code.length, 6);

  const totp = await vault.generateTotp({ itemId: "cipher-gh", timestampSecs: 59 });
  assert.equal(totp.code, "287082");
  assert.equal(totp.periodSeconds, 30);

  const created = await vault.createItem({
    name: "GitLab",
    cipherType: "login",
    login: {
      username: "tanuki",
      password: "GITLAB_PASSWORD_1",
      uris: [{ uri: "https://gitlab.com/users/sign_in", matchType: 0 }],
    },
  });
  assert.equal(created.id, "cipher-created");
  assert.equal(created.login?.password, "GITLAB_PASSWORD_1");
  assert.equal(createdBodies.length, 1);

  const updated = await vault.updateItem({
    id: "cipher-gh",
    login: {
      password: "ROTATED_PW_456",
    },
  });
  assert.equal(updated.login?.password, "ROTATED_PW_456");
  const lastUpdatedBody = updatedBodies[0];
  assert.ok(lastUpdatedBody);
  assert.deepEqual(lastUpdatedBody.futureCipherField, { nested: 99 });
  assert.equal(
    (lastUpdatedBody.login as Record<string, unknown>).futureLoginField,
    "keep-login-extra",
  );
  assert.equal((lastUpdatedBody.passwordHistory as unknown[]).length, 1);

  const report = await vault.analyzeVault();
  assert.equal(report.totalLogins, 2);

  forceExpiredAccessTokenOnce = true;
  const refreshedSync = await vault.sync();
  assert.equal(refreshedSync.ciphers, 3);
  assert.equal(currentAccessToken, "access-tok-2");

  const restartedVault = new StandaloneVault({
    wasm,
    localStorage,
    sessionStorage,
    fetchImpl: mockFetch,
    nowMs: () => clockMs,
  });
  const restartedStatus = await restartedVault.getStatus();
  assert.equal(restartedStatus.status, "unlocked");
  const restartedMatched = await restartedVault.listItemsForUri("https://gitlab.com");
  assert.equal(restartedMatched[0]?.id, "cipher-created");

  await restartedVault.lock();
  assert.equal((await restartedVault.getStatus()).status, "locked");
  assert.equal(sessionStorage.data.size, 0);

  await assert.rejects(
    () => restartedVault.getItem("cipher-gh"),
    (err: unknown) => err instanceof VaultError && err.code === "locked",
  );

  const wrongUnlockSecret = "WRONG_MASTER_PW_CANARY";
  await assert.rejects(
    () => restartedVault.unlockWithPassword(wrongUnlockSecret),
    (err: unknown) => {
      assert.ok(err instanceof VaultError);
      assert.equal(err.code, "authFailed");
      assert.equal(err.message.includes(wrongUnlockSecret), false);
      return true;
    },
  );

  const unlockedAgain = await restartedVault.unlockWithPassword(masterPassword);
  assert.equal(unlockedAgain.status, "unlocked");
  assert.ok(sessionStorage.data.size > 0);
  const afterUnlockItem = await restartedVault.getItem("cipher-gh");
  assert.equal(afterUnlockItem.login?.password, "ROTATED_PW_456");

  const unavailableNative = new NativeClient({ connectNative: unavailableNativeHost() });
  const router = new VaultRouter({
    nativeClient: unavailableNative,
    standaloneVault: restartedVault,
    wasmClient: wasm,
    settingsStore,
    alarms,
  });
  await router.handleAlarm("rc.idle-lock");
  assert.equal((await restartedVault.getStatus()).status, "locked");
  assert.equal(sessionStorage.data.size, 0);

  await restartedVault.signOut();
  assert.equal((await restartedVault.getStatus()).status, "signedOut");
  assert.equal(sessionStorage.data.size, 0);
  assert.equal(localStorage.data.has("rc.standalone.account.v1"), false);
  assert.equal(localStorage.data.has("rc.standalone.cache.v1"), false);
});

test("StandaloneVault supports loopback HTTP, remember-device 2FA token, Argon2id, and sync key fallback", async () => {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();

  const email = "bob@example.org";
  const masterPassword = "argon2-master-password";
  const kdf = { type: "argon2id" as const, iterations: 2, memoryMb: 16, parallelism: 2 };
  const proof = await wasm.deriveLoginProof({ email, masterPassword, kdf });
  const rawUserKeyBytes = new Uint8Array(64).fill(7);
  const userKeyB64 = Buffer.from(rawUserKeyBytes).toString("base64");
  const protectedKey = (
    await wasm.unlockWithKeys({
      userKey: userKeyB64,
      wrappingKey: proof.stretchedKey,
    })
  ).wrappedUserKey!;

  let loginCalls = 0;
  const mockFetch: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const method = init?.method ?? "GET";
    const bodyText = typeof init?.body === "string" ? init.body : "";

    if (url === "http://127.0.0.1:8080/identity/accounts/prelogin") {
      return new Response(
        JSON.stringify({ Kdf: 1, KdfIterations: 2, KdfMemory: 16, KdfParallelism: 2 }),
        { status: 200 },
      );
    }
    if (url === "http://127.0.0.1:8080/identity/connect/token") {
      loginCalls += 1;
      const form = new URLSearchParams(bodyText);
      const provider = form.get("twoFactorProvider");
      const token = form.get("twoFactorToken");
      if (loginCalls === 1) {
        assert.equal(provider, "0");
        assert.equal(token, "111222");
        assert.equal(form.get("twoFactorRemember"), "1");
        return new Response(
          JSON.stringify({
            access_token: "loopback-tok-1",
            token_type: "Bearer",
            expires_in: 3600,
            TwoFactorToken: "remember-me-token",
          }),
          { status: 200 },
        );
      }
      assert.equal(provider, "5");
      assert.equal(token, "remember-me-token");
      return new Response(
        JSON.stringify({
          access_token: "loopback-tok-2",
          token_type: "Bearer",
          expires_in: 3600,
          Key: protectedKey,
        }),
        { status: 200 },
      );
    }
    if (url === "http://127.0.0.1:8080/api/sync") {
      return new Response(
        JSON.stringify({
          object: "sync",
          profile: {
            object: "profile",
            id: "bob-1",
            email: "bob@example.org",
            kdf: 1,
            kdfIterations: 2,
            kdfMemory: 16,
            kdfParallelism: 2,
            key: protectedKey,
          },
          folders: [],
          collections: [],
          ciphers: [],
        }),
        { status: 200 },
      );
    }
    if (url === "http://127.0.0.1:8080/api/ciphers" && method === "POST") {
      const bodyObj = JSON.parse(bodyText) as Record<string, unknown>;
      return new Response(
        JSON.stringify({
          object: "cipher",
          id: "cf-api-1",
          folderId: bodyObj.folderId ?? null,
          type: bodyObj.type,
          name: bodyObj.name,
          notes: bodyObj.notes ?? null,
          favorite: bodyObj.favorite ?? false,
          fields: bodyObj.fields ?? null,
          secureNote: bodyObj.secureNote ?? null,
          revisionDate: "2026-05-03T00:00:00Z",
        }),
        { status: 200 },
      );
    }
    return new Response("Not found", { status: 404 });
  };

  const vault = new StandaloneVault({
    wasm,
    localStorage,
    sessionStorage,
    fetchImpl: mockFetch,
  });

  const first = await vault.signIn({
    baseUrl: "http://127.0.0.1:8080",
    email,
    masterPassword,
    twoFactor: { provider: 0, token: "111222", remember: true },
  });
  assert.equal(first.status, "unlocked");

  await vault.lock();
  const second = await vault.signIn({
    baseUrl: "http://127.0.0.1:8080",
    email,
    masterPassword,
  });
  assert.equal(second.status, "unlocked");
  assert.equal(loginCalls, 2);

  const generated = await vault.generatePassphrase({ wordCount: 4, separator: "." });
  assert.equal(generated.passphrase.split(".").length, 4);

  const rawTotp = await vault.generateTotp({
    secret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
    timestampSecs: 59,
  });
  assert.equal(rawTotp.code, "287082");

  const noteItem = await vault.createItem({
    cipherType: "secureNote",
    name: "Cloudflare",
    fields: [{ name: "token", fieldType: "hidden", value: "cf_secret_1234567890" }],
    secureNote: { noteType: 0 },
  });
  assert.equal(noteItem.id, "cf-api-1");
  assert.equal(noteItem.cipherType, "secureNote");
  assert.equal(noteItem.fields[0]?.value, "cf_secret_1234567890");

  const searchHits = await vault.searchItems("cloud");
  assert.equal(searchHits.length, 1);
  assert.equal(searchHits[0]?.id, "cf-api-1");
});

async function signedInPasskeyVault(): Promise<StandaloneVault> {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();

  const email = "passkey@example.com";
  const masterPassword = "Passkey-Master-Password!26";
  const kdf = { type: "pbkdf2" as const, iterations: 5000 };
  const proof = await wasm.deriveLoginProof({ email, masterPassword, kdf });
  const rawUserKeyBytes = new Uint8Array(64).fill(9);
  const userKeyB64 = Buffer.from(rawUserKeyBytes).toString("base64");
  const protectedKey = (
    await wasm.unlockWithKeys({
      userKey: userKeyB64,
      wrappingKey: proof.stretchedKey,
    })
  ).wrappedUserKey!;

  const existingLoginReq = (
    await wasm.encryptNewItem({
      userKey: userKeyB64,
      item: {
        cipherType: 1,
        name: "Existing Site",
        login: {
          username: "existing@example.org",
          password: "EXISTING_PASSWORD_1",
          uris: [{ uri: "https://example.org", matchType: 0 }],
        },
      },
    })
  ).cipherRequest;

  const ciphers: Array<Record<string, unknown>> = [
    {
      object: "cipher",
      id: "cipher-existing-1",
      type: existingLoginReq.type,
      name: existingLoginReq.name,
      favorite: false,
      login: existingLoginReq.login,
      revisionDate: "2026-05-01T00:00:00Z",
    },
  ];
  let nextCreatedId = 1;

  const mockFetch: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const method = init?.method ?? "GET";
    const bodyText = typeof init?.body === "string" ? init.body : "";

    if (url === "https://vault.pk.test/identity/accounts/prelogin") {
      return new Response(JSON.stringify({ kdf: 0, kdfIterations: 5000 }), { status: 200 });
    }
    if (url === "https://vault.pk.test/identity/connect/token") {
      return new Response(
        JSON.stringify({
          access_token: "pk-tok-1",
          token_type: "Bearer",
          expires_in: 3600,
          refresh_token: "pk-ref-1",
          Key: protectedKey,
        }),
        { status: 200 },
      );
    }
    if (url === "https://vault.pk.test/api/sync" && method === "GET") {
      return new Response(
        JSON.stringify({
          object: "sync",
          profile: {
            object: "profile",
            id: "user-pk",
            email,
            kdf: 0,
            kdfIterations: 5000,
            key: protectedKey,
          },
          folders: [],
          collections: [],
          ciphers,
        }),
        { status: 200 },
      );
    }
    if (url === "https://vault.pk.test/api/ciphers" && method === "POST") {
      const reqBody = JSON.parse(bodyText) as Record<string, unknown>;
      const id = `cipher-pk-${nextCreatedId++}`;
      const created = {
        object: "cipher",
        id,
        type: reqBody.type,
        name: reqBody.name,
        notes: reqBody.notes ?? null,
        favorite: reqBody.favorite ?? false,
        login: reqBody.login ?? null,
        revisionDate: "2026-05-02T00:00:00Z",
        creationDate: "2026-05-02T00:00:00Z",
      };
      ciphers.push(created);
      return new Response(JSON.stringify(created), { status: 200 });
    }
    if (url.startsWith("https://vault.pk.test/api/ciphers/") && method === "PUT") {
      const id = url.split("/").pop()!;
      const reqBody = JSON.parse(bodyText) as Record<string, unknown>;
      const idx = ciphers.findIndex((c) => c.id === id);
      const updated = {
        ...ciphers[idx],
        ...reqBody,
        id,
        revisionDate: "2026-05-03T00:00:00Z",
      };
      ciphers[idx] = updated;
      return new Response(JSON.stringify(updated), { status: 200 });
    }
    return new Response("Not found", { status: 404 });
  };

  let nowMs = 1770000000000;
  const vault = new StandaloneVault({
    wasm,
    localStorage,
    sessionStorage,
    fetchImpl: mockFetch,
    nowMs: () => nowMs,
  });

  await vault.signIn({
    baseUrl: "https://vault.pk.test",
    email,
    masterPassword,
  });
  await vault.sync();
  return vault;
}

function userVerifiedFlag(authenticatorData: string): boolean {
  return (Buffer.from(authenticatorData, "base64url")[32]! & 0x04) !== 0;
}

test("StandaloneVault creates, attaches, lists, and asserts passkeys with server sync and persistence", async () => {
  const vault = await signedInPasskeyVault();

  const created = await vault.createPasskey({
    rpId: "example.com",
    rpName: "Example App",
    userHandle: Buffer.from("user-handle-1").toString("base64url"),
    userName: "alice@example.com",
    userDisplayName: "Alice",
    challenge: Buffer.from("create-challenge-1").toString("base64url"),
    origin: "https://example.com",
    pubKeyCredParams: [-7],
    itemName: "Example Passkey",
  });
  assert.equal(created.itemId, "cipher-pk-1");
  assert.equal(created.itemName, "Example Passkey");
  assert.equal(created.algorithm, -7);

  const attached = await vault.createPasskey({
    rpId: "example.org",
    rpName: "Existing Site",
    userHandle: Buffer.from("user-handle-2").toString("base64url"),
    userName: "existing@example.org",
    challenge: Buffer.from("create-challenge-2").toString("base64url"),
    origin: "https://example.org",
    pubKeyCredParams: [-8],
    targetItemId: "cipher-existing-1",
  });
  assert.equal(attached.itemId, "cipher-existing-1");
  assert.equal(attached.algorithm, -8);

  const existingDetail = await vault.getItem("cipher-existing-1");
  assert.equal(existingDetail.login?.password, "EXISTING_PASSWORD_1");
  assert.equal(existingDetail.login?.fido2Credentials?.length, 1);

  await assert.rejects(
    () =>
      vault.createPasskey({
        rpId: "example.com",
        userHandle: Buffer.from("user-handle-1").toString("base64url"),
        userName: "alice@example.com",
        challenge: Buffer.from("create-challenge-3").toString("base64url"),
        origin: "https://example.com",
        excludeCredentialIds: [created.rawId],
      }),
    (err: unknown) => err instanceof VaultError && err.code === "conflict",
  );

  const listed = await vault.listPasskeysForRp({ rpId: "example.com" });
  assert.equal(listed.length, 1);
  assert.equal(listed[0]?.credentialId, created.rawId);
  assert.equal("keyValue" in (listed[0] as unknown as Record<string, unknown>), false);

  const asserted = await vault.assertPasskey({
    itemId: created.itemId,
    credentialId: created.rawId,
    rpId: "example.com",
    challenge: Buffer.from("assert-challenge-1").toString("base64url"),
    origin: "https://app.example.com",
  });
  assert.equal(asserted.id, created.rawId);
  assert.equal(asserted.userHandle, Buffer.from("user-handle-1").toString("base64url"));
  assert.equal(asserted.counterUpdated, false);
});

test("StandaloneVault signs unverified unless told otherwise and lists reprompt items only when asked to include them", async () => {
  const vault = await signedInPasskeyVault();
  const created = await vault.createPasskey({
    rpId: "example.com",
    userHandle: Buffer.from("user-handle-uv").toString("base64url"),
    userName: "alice@example.com",
    challenge: Buffer.from("create-challenge-uv").toString("base64url"),
    origin: "https://example.com",
    pubKeyCredParams: [-7],
    itemName: "Unverified Passkey",
  });
  assert.equal(userVerifiedFlag(created.authenticatorData), false);

  const assertion = {
    itemId: created.itemId,
    credentialId: created.rawId,
    rpId: "example.com",
    challenge: Buffer.from("assert-challenge-uv").toString("base64url"),
    origin: "https://example.com",
  };
  assert.equal(userVerifiedFlag((await vault.assertPasskey(assertion)).authenticatorData), false);
  const verified = await vault.assertPasskey({ ...assertion, userVerified: true });
  assert.equal(userVerifiedFlag(verified.authenticatorData), true);

  const plainListing = await vault.listPasskeysForRp({ rpId: "example.com" });
  assert.equal(plainListing.length, 1);

  await vault.updateItem({ id: created.itemId, reprompt: 1 });
  assert.deepEqual(await vault.listPasskeysForRp({ rpId: "example.com" }), []);
  assert.deepEqual(await vault.listPasskeysForRp({ rpId: "example.com" }, { includeReprompt: false }), []);
  assert.deepEqual(
    await vault.listPasskeysForRp({ rpId: "example.com", allowCredentialIds: [created.rawId] }),
    [],
  );
  for (const params of [{ rpId: "example.com" }, { rpId: "example.com", allowCredentialIds: [created.rawId] }]) {
    const included = await vault.listPasskeysForRp(params, { includeReprompt: true });
    assert.equal(included.length, 1);
    assert.equal(included[0]?.itemId, created.itemId);
    assert.equal(included[0]?.credentialId, created.rawId);
    assert.deepEqual(Object.keys(included[0]!).sort(), Object.keys(plainListing[0]!).sort());
    assert.equal("keyValue" in (included[0] as unknown as Record<string, unknown>), false);
  }
  await assert.rejects(
    () =>
      vault.createPasskey({
        rpId: "example.com",
        userHandle: Buffer.from("user-handle-uv").toString("base64url"),
        userName: "alice@example.com",
        challenge: Buffer.from("create-challenge-uv-2").toString("base64url"),
        origin: "https://example.com",
        excludeCredentialIds: [created.rawId],
      }),
    (err: unknown) => err instanceof VaultError && err.code === "conflict",
  );
});

test("StandaloneVault builds an API credential with the WASM builder and refuses a bad expiry", async () => {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const vault = new StandaloneVault({
    wasm,
    localStorage: new MemoryStorageArea(),
    sessionStorage: new MemoryStorageArea(),
  });
  const built = await vault.buildApiCredential({
    name: " Stripe ",
    notes: "rotate",
    favorite: true,
    folderId: "folder-1",
    login: {
      username: "key-id",
      password: "tok_123",
      uris: [{ uri: "https://api.example", matchType: null }],
    },
    expiry: "2027-03-01",
    extraFields: [{ name: "Scope", fieldType: "text", value: "read" }],
  });
  assert.equal(built.name, "Stripe");
  assert.equal(built.notes, "rotate");
  assert.equal(built.favorite, true);
  assert.equal(built.folderId, "folder-1");
  assert.deepEqual(
    built.fields?.map((f) => [f.name, f.value]),
    [
      ["Real Coffee kind", "api-credential"],
      ["Expires", "2027-03-01"],
      ["Scope", "read"],
    ],
  );
  await assert.rejects(
    vault.buildApiCredential({ name: "Bad", login: { password: "tok_123" }, expiry: "soon" }),
    (error: unknown) => error instanceof VaultError && !String(error.message).includes("tok_123"),
  );
});
