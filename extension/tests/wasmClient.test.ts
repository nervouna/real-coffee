import assert from "node:assert/strict";
import test from "node:test";
import { WasmClient, WasmError } from "../src/wasm/client.ts";
import { readBuiltWasmBytes } from "./testHelpers.ts";

const PROTECTED_KEY =
  "2.AAECAwQFBgcICQoLDA0ODw==|YxOr+InRSmfJ9RR0BhDuQytZ7SLPDxv5a2uX5vzEhppUiDvmB1QDCAmg9yYIYZNwK1nM4dX5AqRZ6ZR07bynyNo7Sc5wC/Tiq2KvoxiKfjk=|3VPsIqLPmlM27TZeiAvKCDsVSB3OqPUCf7TVI08gP8k=";

test("WasmClient executes real rc_wasm.wasm operations via ArrayBuffer fallback", async () => {
  const client = await WasmClient.fromBytes(readBuiltWasmBytes());

  const version = await client.version();
  assert.equal(typeof version.version, "string");
  assert.ok(version.version.length > 0);

  const proof = await client.deriveLoginProof({
    email: "  Alice.Example@Bitwarden.COM \n",
    masterPassword: "correct horse battery staple",
    kdf: { type: "pbkdf2", iterations: 5000 },
  });
  assert.equal(
    proof.masterPasswordHash,
    "fQv7aTY1M8PdzmmzAnCfcsxc3xUXI5Ea0nlHraNhoWY=",
  );

  const wrappingBytes = new Uint8Array(64);
  for (let i = 0; i < 64; i += 1) {
    wrappingBytes[i] = (i + 17) & 0xff;
  }
  const wrappingKey = Buffer.from(wrappingBytes).toString("base64");

  const unlocked = await client.unlockWithKeys({
    stretchedKey: proof.stretchedKey,
    protectedKey: PROTECTED_KEY,
    wrappingKey,
  });
  assert.ok(unlocked.verifier.startsWith("2."));
  assert.ok(unlocked.wrappedUserKey?.startsWith("2."));

  const unwrapped = await client.unlockWithKeys({
    stretchedKey: wrappingKey,
    protectedKey: unlocked.wrappedUserKey,
    verifier: unlocked.verifier,
  });
  assert.equal(unwrapped.userKey, unlocked.userKey);

  const encryptedNew = await client.encryptNewItem({
    state: unlocked.state,
    item: {
      cipherType: 1,
      folderId: "folder-1",
      name: "GitHub",
      notes: "wasm client note",
      favorite: true,
      login: {
        username: "octocat",
        password: "INITIAL_PASSWORD_1",
        totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
        uris: [{ uri: "https://github.com/login", matchType: 0 }],
      },
    },
  });
  const req = encryptedNew.cipherRequest;
  assert.equal(req.type, 1);
  assert.notEqual(req.name, "GitHub");

  const syntheticCipher = {
    object: "cipher",
    id: "cipher-1",
    folderId: req.folderId ?? null,
    type: req.type,
    name: req.name,
    notes: req.notes ?? null,
    favorite: req.favorite,
    login: {
      ...(req.login ?? {}),
      futureLoginField: "preserved",
    },
    revisionDate: "2026-05-01T00:00:00Z",
    futureCipherField: { keep: true },
  };

  const decrypted = await client.decryptSyncPayload({
    state: unlocked.state,
    sync: {
      object: "sync",
      profile: {
        object: "profile",
        id: "user-1",
        email: "alice.example@bitwarden.com",
        kdf: 0,
        kdfIterations: 5000,
      },
      folders: [],
      collections: [],
      ciphers: [syntheticCipher],
    },
  });
  assert.equal(decrypted.items.length, 1);
  const item = decrypted.items[0];
  assert.ok(item);
  assert.equal(item.name, "GitHub");
  assert.equal(item.login?.password, "INITIAL_PASSWORD_1");

  const rotated = {
    ...item,
    login: {
      ...item.login!,
      password: "ROTATED_PASSWORD_2",
    },
  };
  const updated = await client.encryptUpdateItem({
    state: unlocked.state,
    existingCipher: syntheticCipher,
    item: rotated,
    nowUnixSecs: 1770000000,
  });
  assert.deepEqual(updated.cipherRequest.futureCipherField, { keep: true });
  assert.equal(updated.cipherRequest.login?.futureLoginField, "preserved");
  assert.equal(updated.cipherRequest.passwordHistory?.length, 1);

  const matched = await client.matchingItems({
    targetUri: "https://gist.github.com/octocat",
    items: decrypted.items,
  });
  assert.equal(matched.items.length, 1);

  const searched = await client.searchItems({
    items: decrypted.items,
    query: "git",
    contextUri: "https://gist.github.com/",
  });
  assert.equal(searched.hits.length, 1);
  assert.equal(searched.hits[0]?.domainMatched, true);

  const totp = await client.generateTotp({
    rawSecret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
    timestampSecs: 59,
  });
  assert.equal(totp.code, "287082");
  assert.equal(totp.period, 30);
  assert.equal(totp.remainingSecs, 1);

  const pw = await client.generatePassword({
    length: 22,
    uppercase: { enabled: true, minCount: 2 },
    lowercase: { enabled: true, minCount: 2 },
    digits: { enabled: true, minCount: 2 },
    symbols: { enabled: true, minCount: 2 },
    excludeAmbiguous: true,
  });
  assert.equal(pw.password.length, 22);

  const phrase = await client.generatePassphrase({
    wordCount: 5,
    separator: ".",
    capitalize: true,
    includeNumber: true,
  });
  assert.equal(phrase.passphrase.split(".").length, 5);

  const report = await client.analyzeVault({ items: decrypted.items });
  assert.equal(report.report.totalLogins, 1);

  const createdPk = await client.createPasskey({
    state: unlocked.state,
    rpId: "example.com",
    rpName: "Example",
    userHandle: Buffer.from("wasm-user-handle").toString("base64url"),
    userName: "alice@example.com",
    userDisplayName: "Alice",
    challenge: Buffer.from("wasm-create-challenge").toString("base64url"),
    origin: "https://login.example.com",
    pubKeyCredParams: [-7],
    nowUnixSecs: 1770000000,
  });
  assert.equal(createdPk.algorithm, -7);
  assert.equal(createdPk.id, createdPk.rawId);
  assert.deepEqual(createdPk.transports, ["internal"]);
  assert.ok(createdPk.cipherRequest?.name.startsWith("2."));

  const pkCipher = {
    id: "cipher-pk-1",
    type: createdPk.cipherRequest!.type,
    name: createdPk.cipherRequest!.name,
    favorite: createdPk.cipherRequest!.favorite,
    login: createdPk.cipherRequest!.login,
    revisionDate: "2026-05-01T00:00:00Z",
  };
  const pkDecrypted = await client.decryptSyncPayload({
    state: unlocked.state,
    sync: { object: "sync", folders: [], collections: [], ciphers: [pkCipher] },
  });
  pkDecrypted.items[0]!.login!.fido2Credentials![0]!.counter = "2";

  const listedPk = await client.listPasskeysForRp({
    items: pkDecrypted.items,
    rpId: "example.com",
  });
  assert.equal(listedPk.passkeys.length, 1);
  assert.equal(listedPk.passkeys[0]?.rawId, createdPk.rawId);

  const assertedPk = await client.assertPasskey({
    state: unlocked.state,
    items: pkDecrypted.items,
    credentialId: createdPk.rawId,
    rpId: "example.com",
    challenge: Buffer.from("wasm-assert-challenge").toString("base64url"),
    origin: "https://app.example.com",
    existingCipher: pkCipher,
    nowUnixSecs: 1770000060,
  });
  assert.equal(assertedPk.counterUpdated, true);
  assert.equal(assertedPk.credential.counter, "3");
  assert.equal(assertedPk.userHandle, Buffer.from("wasm-user-handle").toString("base64url"));

  const verifiedPk = await client.verifyPasskeySignature({
    publicKeyCose: createdPk.publicKeyCose,
    authenticatorData: assertedPk.authenticatorData,
    clientDataJson: assertedPk.clientDataJson,
    signature: assertedPk.signature,
  });
  assert.equal(verifiedPk.valid, true);
});

test("WasmClient uses WebAssembly.instantiateStreaming when available and redacts secrets on error", async () => {
  const bytes = readBuiltWasmBytes();
  let streamingCalled = false;
  const originalInstantiateStreaming = WebAssembly.instantiateStreaming;

  Object.defineProperty(WebAssembly, "instantiateStreaming", {
    configurable: true,
    value: async (
      source: Response | PromiseLike<Response>,
      imports: WebAssembly.Imports,
    ) => {
      streamingCalled = true;
      const resp = await source;
      const buf = await resp.arrayBuffer();
      return WebAssembly.instantiate(buf, imports);
    },
  });

  try {
    const client = await WasmClient.fromUrl("https://extension.local/wasm/rc_wasm.wasm", {
      fetchImpl: async () =>
        new Response(new Uint8Array(bytes), {
          status: 200,
          headers: { "Content-Type": "application/wasm" },
        }),
    });
    assert.equal(streamingCalled, true);

    const secretCanary = "CANARY_SECRET_PASSWORD_987";
    await assert.rejects(
      () =>
        client.deriveLoginProof({
          email: "alice@example.com",
          masterPassword: secretCanary,
          kdf: { type: "pbkdf2", iterations: 0 },
        }),
      (err: unknown) => {
        assert.ok(err instanceof WasmError);
        assert.equal(err.code, "invalid_input");
        assert.equal(err.message.includes(secretCanary), false);
        return true;
      },
    );
  } finally {
    Object.defineProperty(WebAssembly, "instantiateStreaming", {
      configurable: true,
      value: originalInstantiateStreaming,
    });
  }
});

test("WasmClient.analyzeVault sends today's UTC date unless one is given", async () => {
  const client = await WasmClient.fromBytes(readBuiltWasmBytes());
  const sent: Array<{ method: string; params: unknown }> = [];
  const realInvoke = client.invoke.bind(client);
  client.invoke = (async (method: string, params?: unknown, secrets?: readonly string[]) => {
    sent.push({ method, params });
    return realInvoke(method, params, secrets);
  }) as typeof client.invoke;

  await client.analyzeVault({ items: [] });
  await client.analyzeVault({ items: [], today: "2030-01-02" });

  const todayParam = (sent[0]?.params as { today?: string }).today;
  assert.equal(sent[0]?.method, "analyzeVault");
  assert.match(todayParam ?? "", /^\d{4}-\d{2}-\d{2}$/);
  assert.equal(todayParam, new Date().toISOString().slice(0, 10));
  assert.equal((sent[1]?.params as { today?: string }).today, "2030-01-02");
});

test("WasmClient builds API credentials and reports expiring ones", async () => {
  const client = await WasmClient.fromBytes(readBuiltWasmBytes());
  const built = await client.newApiCredential({
    name: "Stripe",
    login: { username: "svc", password: "tok_123" },
    expiry: "2026-12-20",
  });
  const report = await client.analyzeVault({
    items: [{ ...built.item, id: "api-1" }],
    today: "2026-12-11",
  });
  assert.deepEqual(report.report.expiringCredentials, [
    { itemId: "api-1", itemName: "Stripe", username: "svc", expiry: "2026-12-20" },
  ]);

  await assert.rejects(
    client.newApiCredential({
      name: "Bad",
      login: { username: "svc", password: "tok_123" },
      expiry: "not-a-date",
    }),
    WasmError,
  );
  await assert.rejects(client.analyzeVault({ items: [], today: "nope" }), WasmError);
});
