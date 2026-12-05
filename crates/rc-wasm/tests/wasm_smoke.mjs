import assert from "node:assert/strict";
import crypto, { webcrypto } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

if (!globalThis.crypto || typeof globalThis.crypto.getRandomValues !== "function") {
  Object.defineProperty(globalThis, "crypto", {
    value: webcrypto,
    configurable: true,
  });
}

const scriptDir = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(scriptDir, "..", "..", "..");
const wasmPath = path.join(repoRoot, "extension", "wasm", "rc_wasm.wasm");
const wasmBytes = fs.readFileSync(wasmPath);
const wasmModule = new WebAssembly.Module(wasmBytes);

const imports = WebAssembly.Module.imports(wasmModule);
assert.equal(imports.length, 1);
assert.deepEqual(imports[0], {
  module: "env",
  name: "rc_wasm_get_random",
  kind: "function",
});
assert.equal(
  imports.some(
    (imp) => imp.module.includes("wbindgen") || imp.name.includes("wbindgen"),
  ),
  false,
);

const exportNames = new Set(
  WebAssembly.Module.exports(wasmModule).map((exp) => exp.name),
);
for (const required of [
  "memory",
  "rc_wasm_alloc",
  "rc_wasm_dealloc",
  "rc_wasm_free_result",
  "rc_wasm_invoke",
]) {
  assert.ok(exportNames.has(required), `missing export ${required}`);
}

let instance;
const { instance: instantiated } = await WebAssembly.instantiate(wasmBytes, {
  env: {
    rc_wasm_get_random(ptr, len) {
      try {
        const start = ptr >>> 0;
        const total = len >>> 0;
        for (let offset = 0; offset < total; offset += 65536) {
          const chunk = Math.min(65536, total - offset);
          const view = new Uint8Array(
            instance.exports.memory.buffer,
            start + offset,
            chunk,
          );
          globalThis.crypto.getRandomValues(view);
        }
        return 0;
      } catch {
        return -1;
      }
    },
  },
});
instance = instantiated;

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function invoke(method, params = {}) {
  const payload = encoder.encode(JSON.stringify({ method, params }));
  const ptr = instance.exports.rc_wasm_alloc(payload.length);
  assert.notEqual(ptr, 0);
  try {
    new Uint8Array(
      instance.exports.memory.buffer,
      ptr,
      payload.length,
    ).set(payload);
    const packed = instance.exports.rc_wasm_invoke(ptr, payload.length);
    const outPtr = Number((packed >> 32n) & 0xffffffffn);
    const outLen = Number(packed & 0xffffffffn);
    assert.notEqual(outPtr, 0);
    assert.notEqual(outLen, 0);
    try {
      const jsonText = decoder.decode(
        new Uint8Array(instance.exports.memory.buffer, outPtr, outLen),
      );
      return JSON.parse(jsonText);
    } finally {
      instance.exports.rc_wasm_free_result(packed);
    }
  } finally {
    instance.exports.rc_wasm_dealloc(ptr, payload.length);
  }
}

const versionResp = invoke("version");
assert.equal(versionResp.ok, true);
assert.equal(typeof versionResp.result.version, "string");
assert.ok(versionResp.result.version.length > 0);

const pbkdf2Resp = invoke("deriveLoginProof", {
  email: "  Alice.Example@Bitwarden.COM \n",
  masterPassword: "correct horse battery staple",
  kdf: { type: "pbkdf2", iterations: 1000 },
});
assert.equal(pbkdf2Resp.ok, true);
assert.equal(
  pbkdf2Resp.result.masterPasswordHash,
  "ZqulHWNQKRHlebn6I4uxyE5789745+hYNwO8xqaWg14=",
);
assert.equal(
  Buffer.from(pbkdf2Resp.result.stretchedKey, "base64").length,
  64,
);

const argon2Resp = invoke("deriveLoginProof", {
  email: "  Bob@Example.ORG  ",
  masterPassword: "argon2-master-password",
  kdf: { type: "argon2id", iterations: 2, memoryMb: 16, parallelism: 2 },
});
assert.equal(argon2Resp.ok, true);
assert.equal(
  argon2Resp.result.masterPasswordHash,
  "s/xKrfetpFm1gmb9qeQLVDAgjrHr4kM3+TbCQVLCBdU=",
);

const protectedKey =
  "2.AAECAwQFBgcICQoLDA0ODw==|MmwByc6jwaa1PsI5Tyu7hdD1I2uHvAL/ia+XPKWG73ecH4pftYNprN7Twmmr1/YEg8oJZJ1WH7EY5GbnjfNEaC6LYUIdtpEdA+5U9bUe76w=|3ijlPB0xtF4+kw3FPTGfTYzIDNeM1QdNUEqPhw0k/I0=";

const unlockResp = invoke("unlockWithKeys", {
  stretchedKey: pbkdf2Resp.result.stretchedKey,
  protectedKey,
});
assert.equal(unlockResp.ok, true);
const rawUserKey = Buffer.from(unlockResp.result.userKey, "base64");
assert.equal(rawUserKey.length, 64);
for (let i = 0; i < 64; i += 1) {
  assert.equal(rawUserKey[i], i);
}
assert.ok(unlockResp.result.verifier.startsWith("2."));

const reVerifyResp = invoke("unlockWithKeys", {
  userKey: unlockResp.result.userKey,
  verifier: unlockResp.result.verifier,
});
assert.equal(reVerifyResp.ok, true);

const newItemResp = invoke("encryptNewItem", {
  state: unlockResp.result.state,
  item: {
    cipherType: 1,
    folderId: "folder-1",
    name: "GitHub",
    notes: "wasm note",
    favorite: true,
    login: {
      username: "octocat",
      password: "INITIAL_WASM_PASSWORD",
      totp: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
      uris: [{ uri: "https://github.com/login", matchType: 0 }],
    },
  },
});
assert.equal(newItemResp.ok, true);
const encReq = newItemResp.result.cipherRequest;
assert.equal(encReq.type, 1);
assert.ok(encReq.name.startsWith("2."));
assert.notEqual(encReq.name, "GitHub");

const syntheticCipher = {
  object: "cipher",
  id: "cipher-wasm-1",
  folderId: encReq.folderId,
  type: encReq.type,
  name: encReq.name,
  notes: encReq.notes,
  favorite: encReq.favorite,
  login: {
    ...encReq.login,
    futureLoginField: "kept-across-wasm",
  },
  revisionDate: "2026-05-01T00:00:00Z",
  futureCipherField: { nested: 42 },
};

const syncResp = invoke("decryptSyncPayload", {
  state: unlockResp.result.state,
  sync: {
    object: "sync",
    profile: {
      object: "profile",
      id: "user-1",
      email: "alice.example@bitwarden.com",
      kdf: 0,
      kdfIterations: 1000,
    },
    folders: [],
    collections: [],
    ciphers: [syntheticCipher],
  },
});
assert.equal(syncResp.ok, true);
assert.equal(syncResp.result.items.length, 1);
const decryptedItem = syncResp.result.items[0];
assert.equal(decryptedItem.name, "GitHub");
assert.equal(decryptedItem.login.username, "octocat");
assert.equal(decryptedItem.login.password, "INITIAL_WASM_PASSWORD");

decryptedItem.login.password = "ROTATED_WASM_PASSWORD";
const updateResp = invoke("encryptUpdateItem", {
  state: unlockResp.result.state,
  existingCipher: syntheticCipher,
  item: decryptedItem,
  nowUnixSecs: 1770000000,
});
assert.equal(updateResp.ok, true);
const updatedReq = updateResp.result.cipherRequest;
assert.deepEqual(updatedReq.futureCipherField, { nested: 42 });
assert.equal(updatedReq.login.futureLoginField, "kept-across-wasm");
assert.equal(updatedReq.passwordHistory.length, 1);
assert.equal(updatedReq.login.passwordRevisionDate, "2026-02-02T02:40:00Z");

const totpResp = invoke("generateTotp", {
  rawSecret: "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
  timestampSecs: 59,
});
assert.equal(totpResp.ok, true);
assert.equal(totpResp.result.code, "287082");
assert.equal(totpResp.result.period, 30);
assert.equal(totpResp.result.remainingSecs, 1);

const matchResp = invoke("matchingItems", {
  targetUri: "https://gist.github.com/octocat",
  items: syncResp.result.items,
});
assert.equal(matchResp.ok, true);
assert.equal(matchResp.result.items.length, 1);
assert.equal(matchResp.result.items[0].id, "cipher-wasm-1");

const searchResp = invoke("searchItems", {
  items: syncResp.result.items,
  query: "git",
  contextUri: "https://gist.github.com/",
});
assert.equal(searchResp.ok, true);
assert.equal(searchResp.result.hits.length, 1);
assert.equal(searchResp.result.hits[0].domainMatched, true);

const pwResp = invoke("generatePassword", {
  length: 24,
  uppercase: { enabled: true, minCount: 2 },
  lowercase: { enabled: true, minCount: 2 },
  digits: { enabled: true, minCount: 2 },
  symbols: { enabled: true, minCount: 2 },
  excludeAmbiguous: true,
});
assert.equal(pwResp.ok, true);
assert.equal(pwResp.result.password.length, 24);

const phraseResp = invoke("generatePassphrase", {
  wordCount: 5,
  separator: ".",
  capitalize: true,
  includeNumber: true,
});
assert.equal(phraseResp.ok, true);
assert.equal(phraseResp.result.passphrase.split(".").length, 5);

const apiKeyBuildResp = invoke("buildApiKeyItem", {
  name: "Stripe",
  credential: "sk_test_1234567890",
});
assert.equal(apiKeyBuildResp.ok, true);
const apiKeyItem = { ...apiKeyBuildResp.result.item, id: "api-1" };
const isApiResp = invoke("isApiKeyNote", { item: apiKeyItem });
assert.equal(isApiResp.ok, true);
assert.equal(isApiResp.result.isApiKeyNote, true);
const extractedApiResp = invoke("extractApiKeyNote", { item: apiKeyItem });
assert.equal(extractedApiResp.ok, true);
assert.equal(extractedApiResp.result.apiKeyNote.itemId, "api-1");

const watchtowerResp = invoke("analyzeVault", {
  items: syncResp.result.items,
});
assert.equal(watchtowerResp.ok, true);
assert.equal(watchtowerResp.result.report.totalLogins, 1);

function b64url(bytes) {
  return Buffer.from(bytes).toString("base64url");
}

function verifyNodeSpkiSignature(spkiB64, authDataB64, clientDataB64, sigB64, alg) {
  const spkiDer = Buffer.from(spkiB64, "base64url");
  const authData = Buffer.from(authDataB64, "base64url");
  const clientData = Buffer.from(clientDataB64, "base64url");
  const sig = Buffer.from(sigB64, "base64url");
  const clientHash = crypto.createHash("sha256").update(clientData).digest();
  const signedData = Buffer.concat([authData, clientHash]);
  const keyObj = crypto.createPublicKey({ key: spkiDer, format: "der", type: "spki" });
  const hashAlg = alg === -8 ? null : "sha256";
  assert.equal(crypto.verify(hashAlg, signedData, keyObj, sig), true);
}

for (const alg of [-7, -8]) {
  const createPkResp = invoke("createPasskey", {
    state: unlockResp.result.state,
    rpId: "example.com",
    rpName: "Example",
    userHandle: b64url("wasm-smoke-user-id"),
    userName: "alice@example.com",
    userDisplayName: "Alice",
    challenge: b64url("wasm-smoke-create-challenge"),
    origin: "https://login.example.com",
    pubKeyCredParams: [alg],
    nowUnixSecs: 1770000000,
  });
  assert.equal(createPkResp.ok, true);
  assert.equal(createPkResp.result.algorithm, alg);
  assert.equal(createPkResp.result.credential.counter, "0");

  const pkCipher = {
    object: "cipher",
    id: `cipher-pk-${alg}`,
    type: createPkResp.result.cipherRequest.type,
    name: createPkResp.result.cipherRequest.name,
    favorite: createPkResp.result.cipherRequest.favorite,
    login: createPkResp.result.cipherRequest.login,
    revisionDate: "2026-05-01T00:00:00Z",
  };
  const pkSyncResp = invoke("decryptSyncPayload", {
    state: unlockResp.result.state,
    sync: {
      object: "sync",
      folders: [],
      collections: [],
      ciphers: [pkCipher],
    },
  });
  assert.equal(pkSyncResp.ok, true);
  const pkItems = pkSyncResp.result.items;
  pkItems[0].login.fido2Credentials[0].counter = "2";

  const listPkResp = invoke("listPasskeysForRp", {
    items: pkItems,
    rpId: "app.example.com",
  });
  assert.equal(listPkResp.ok, true);
  assert.equal(listPkResp.result.passkeys.length, 1);

  const assertPkResp = invoke("assertPasskey", {
    state: unlockResp.result.state,
    items: pkItems,
    credentialId: listPkResp.result.passkeys[0].rawId,
    rpId: "example.com",
    challenge: b64url("wasm-smoke-assert-challenge"),
    origin: "https://app.example.com",
    existingCipher: pkCipher,
    nowUnixSecs: 1770000060,
  });
  assert.equal(assertPkResp.ok, true);
  assert.equal(assertPkResp.result.counterUpdated, true);
  assert.equal(assertPkResp.result.credential.counter, "3");
  assert.ok(assertPkResp.result.cipherRequest.login.fido2Credentials[0].counter.startsWith("2."));

  const verifyResp = invoke("verifyPasskeySignature", {
    publicKeyCose: createPkResp.result.publicKeyCose,
    authenticatorData: assertPkResp.result.authenticatorData,
    clientDataJson: assertPkResp.result.clientDataJson,
    signature: assertPkResp.result.signature,
  });
  assert.equal(verifyResp.ok, true);
  assert.equal(verifyResp.result.valid, true);

  verifyNodeSpkiSignature(
    createPkResp.result.publicKeySpki,
    assertPkResp.result.authenticatorData,
    assertPkResp.result.clientDataJson,
    assertPkResp.result.signature,
    alg,
  );
}

const badPwCanary = "CANARY_WASM_SECRET_XYZ";
const errResp = invoke("deriveLoginProof", {
  email: "alice@example.com",
  masterPassword: badPwCanary,
  kdf: { type: "pbkdf2", iterations: 0 },
});
assert.equal(errResp.ok, false);
assert.equal(JSON.stringify(errResp).includes(badPwCanary), false);

const failingRngInstance = await WebAssembly.instantiate(wasmModule, {
  env: {
    rc_wasm_get_random() {
      return -1;
    },
  },
});
const failBytes = encoder.encode(
  JSON.stringify({ method: "generatePassword", params: { length: 12 } }),
);
const failPtr = failingRngInstance.exports.rc_wasm_alloc(failBytes.length);
assert.notEqual(failPtr, 0);
try {
  new Uint8Array(
    failingRngInstance.exports.memory.buffer,
    failPtr,
    failBytes.length,
  ).set(failBytes);
  const packed = failingRngInstance.exports.rc_wasm_invoke(
    failPtr,
    failBytes.length,
  );
  const outPtr = Number((packed >> 32n) & 0xffffffffn);
  const outLen = Number(packed & 0xffffffffn);
  try {
    const out = JSON.parse(
      decoder.decode(
        new Uint8Array(
          failingRngInstance.exports.memory.buffer,
          outPtr,
          outLen,
        ),
      ),
    );
    assert.equal(out.ok, false);
    assert.equal(out.error.code, "crypto");
  } finally {
    failingRngInstance.exports.rc_wasm_free_result(packed);
  }
} finally {
  failingRngInstance.exports.rc_wasm_dealloc(failPtr, failBytes.length);
}
