import assert from "node:assert/strict";
import test from "node:test";
import { VaultError } from "../src/shared/types.ts";
import { StandaloneVault } from "../src/vault/standaloneVault.ts";
import {
  TrustedSessionStorageArea,
  base64ToBytes,
  decryptJsonWithUserKey,
  encryptJsonWithUserKey,
  type SessionAreaLike,
} from "../src/vault/storage.ts";
import { WasmClient } from "../src/wasm/client.ts";
import { MemoryStorageArea, readBuiltWasmBytes } from "./testHelpers.ts";

const PASSWORD = "Correct-Horse-Battery-Staple!42";
const ACCOUNT_KEY = "rc.standalone.account.v1";
const CACHE_KEY = "rc.standalone.cache.v1";
const TOKENS_KEY = "rc.standalone.tokens.v1";
const REMEMBER_KEY = "rc.standalone.remember.v1";
const SESSION_KEY = "rc.standalone.session.v2";
const DEVICE_KEY = "rc.standalone.device.v1";

interface TokenRequest {
  email: string;
  deviceIdentifier: string | null;
  twoFactorToken: string | null;
  provider: string | null;
}

interface ServerOptions {
  host: string;
  email: string;
  requireTwoFactor?: boolean;
}

interface Fixture {
  userKeyB64: string;
  protectedKey: string;
  proof: Awaited<ReturnType<WasmClient["deriveLoginProof"]>>;
}

async function makeFixture(wasm: WasmClient, email: string, seed: number): Promise<Fixture> {
  const kdf = { type: "pbkdf2" as const, iterations: 5000 };
  const proof = await wasm.deriveLoginProof({ email, masterPassword: PASSWORD, kdf });
  const raw = new Uint8Array(64);
  for (let i = 0; i < 64; i += 1) {
    raw[i] = (i * 3 + seed) & 0xff;
  }
  const userKeyB64 = Buffer.from(raw).toString("base64");
  const wrapped = await wasm.unlockWithKeys({ userKey: userKeyB64, wrappingKey: proof.stretchedKey });
  return { userKeyB64, protectedKey: wrapped.wrappedUserKey!, proof };
}

function makeServer(
  fixtures: Map<string, Fixture>,
  servers: ServerOptions[],
  hooks: { syncGate?: () => Promise<void> } = {},
) {
  const tokenRequests: TokenRequest[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url);
    const server = servers.find((s) => s.host === url.host);
    if (!server) {
      return new Response("Not found", { status: 404 });
    }
    const fixture = fixtures.get(server.email)!;
    const bodyText = typeof init?.body === "string" ? init.body : "";
    if (url.pathname === "/identity/accounts/prelogin") {
      return new Response(
        JSON.stringify({ kdf: 0, kdfIterations: 5000, kdfMemory: null, kdfParallelism: null }),
        { status: 200 },
      );
    }
    if (url.pathname === "/identity/connect/token") {
      const form = new URLSearchParams(bodyText);
      tokenRequests.push({
        email: form.get("username") ?? "",
        deviceIdentifier: form.get("deviceIdentifier"),
        twoFactorToken: form.get("twoFactorToken"),
        provider: form.get("twoFactorProvider"),
      });
      if (server.requireTwoFactor && form.get("twoFactorProvider") !== "5" && !form.get("twoFactorToken")) {
        return new Response(
          JSON.stringify({
            error: "invalid_grant",
            error_description: "Two factor required.",
            TwoFactorProviders: [0],
            TwoFactorProviders2: { "0": null },
          }),
          { status: 400 },
        );
      }
      return new Response(
        JSON.stringify({
          access_token: `access-${server.host}`,
          token_type: "Bearer",
          expires_in: 3600,
          refresh_token: `refresh-${server.host}`,
          Key: fixture.protectedKey,
          TwoFactorToken: `remember-${server.host}`,
        }),
        { status: 200 },
      );
    }
    if (url.pathname === "/api/sync") {
      if (hooks.syncGate) {
        await hooks.syncGate();
      }
      return new Response(
        JSON.stringify({
          object: "sync",
          profile: {
            object: "profile",
            id: `user-${server.host}`,
            email: server.email,
            kdf: 0,
            kdfIterations: 5000,
            key: fixture.protectedKey,
          },
          folders: [],
          collections: [],
          ciphers: [],
          marker: `payload-from-${server.host}`,
        }),
        { status: 200 },
      );
    }
    return new Response("Not found", { status: 404 });
  };
  return { fetchImpl, tokenRequests };
}

async function setup(servers: ServerOptions[], hooks: { syncGate?: () => Promise<void> } = {}) {
  const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
  const fixtures = new Map<string, Fixture>();
  let seed = 5;
  for (const server of servers) {
    fixtures.set(server.email, await makeFixture(wasm, server.email, seed));
    seed += 11;
  }
  const localStorage = new MemoryStorageArea();
  const sessionStorage = new MemoryStorageArea();
  const server = makeServer(fixtures, servers, hooks);
  const make = () =>
    new StandaloneVault({ wasm, localStorage, sessionStorage, fetchImpl: server.fetchImpl });
  return { wasm, fixtures, localStorage, sessionStorage, server, make };
}

test("one deviceIdentifier per installation survives lock, sign-out and re-sign-in", async () => {
  const ctx = await setup([{ host: "vault.example.test", email: "alice@example.com" }]);
  const vault = ctx.make();
  const params = {
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  };

  await vault.signIn(params);
  await vault.lock();
  await vault.signIn(params);
  await vault.signOut();
  await vault.signIn(params);

  const restarted = ctx.make();
  await restarted.signOut();
  await restarted.signIn(params);

  const ids = ctx.server.tokenRequests.map((r) => r.deviceIdentifier);
  assert.equal(ids.length, 4);
  assert.ok(ids[0] && ids[0].length > 0);
  assert.equal(new Set(ids).size, 1);
  assert.equal(ctx.localStorage.data.get(DEVICE_KEY), ids[0]);
});

test("session storage holds the user key once and drops the cosmetic wrapping", async () => {
  const ctx = await setup([{ host: "vault.example.test", email: "alice@example.com" }]);
  const { userKeyB64 } = ctx.fixtures.get("alice@example.com")!;
  const vault = ctx.make();
  await vault.signIn({
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  });

  assert.deepEqual(Array.from(ctx.sessionStorage.data.keys()), [SESSION_KEY]);
  assert.deepEqual(ctx.sessionStorage.data.get(SESSION_KEY), { userKey: userKeyB64 });
  const sessionJson = JSON.stringify(Object.fromEntries(ctx.sessionStorage.data.entries()));
  assert.equal(sessionJson.includes("wrappingKey"), false);
  assert.equal(sessionJson.includes("wrappedUserKey"), false);

  const localJson = JSON.stringify(Object.fromEntries(ctx.localStorage.data.entries()));
  assert.equal(localJson.includes(userKeyB64), false);
  assert.equal(localJson.includes(PASSWORD), false);

  const restarted = ctx.make();
  assert.equal((await restarted.getStatus()).status, "unlocked");

  await restarted.lock();
  assert.equal(ctx.sessionStorage.data.size, 0);
  assert.equal((await ctx.make().getStatus()).status, "locked");
});

test("a session key that does not match the stored verifier is rejected and discarded", async () => {
  const ctx = await setup([
    { host: "vault.example.test", email: "alice@example.com" },
    { host: "other.example.test", email: "bob@example.com" },
  ]);
  const vault = ctx.make();
  await vault.signIn({
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  });
  await ctx.sessionStorage.set({
    [SESSION_KEY]: { userKey: ctx.fixtures.get("bob@example.com")!.userKeyB64 },
  });

  const restarted = ctx.make();
  assert.equal((await restarted.getStatus()).status, "locked");
  assert.equal(ctx.sessionStorage.data.has(SESSION_KEY), false);
});

test("token encryption derives a separate HKDF key instead of reusing user-key bytes", async () => {
  const ctx = await setup([{ host: "vault.example.test", email: "alice@example.com" }]);
  const { userKeyB64 } = ctx.fixtures.get("alice@example.com")!;
  const payload = { accessToken: "access-secret", refreshToken: "refresh-secret" };

  const blob = await encryptJsonWithUserKey(userKeyB64, payload);
  const again = await encryptJsonWithUserKey(userKeyB64, payload);
  assert.ok(blob.saltB64.length > 0);
  assert.notEqual(blob.saltB64, again.saltB64);
  assert.notEqual(blob.ctB64, again.ctB64);
  assert.deepEqual(await decryptJsonWithUserKey(userKeyB64, blob), payload);

  const rawKey = base64ToBytes(userKeyB64);
  const legacyKey = await globalThis.crypto.subtle.importKey(
    "raw",
    rawKey.slice(0, 32),
    { name: "AES-GCM" },
    false,
    ["decrypt"],
  );
  await assert.rejects(
    globalThis.crypto.subtle.decrypt(
      { name: "AES-GCM", iv: base64ToBytes(blob.ivB64) },
      legacyKey,
      base64ToBytes(blob.ctB64),
    ),
  );

  await assert.rejects(() =>
    decryptJsonWithUserKey(userKeyB64, { ivB64: blob.ivB64, ctB64: blob.ctB64 } as never),
  );

  const vault = ctx.make();
  await vault.signIn({
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  });
  const stored = ctx.localStorage.data.get(TOKENS_KEY) as { saltB64?: string };
  assert.ok(stored.saltB64);
  assert.equal(JSON.stringify(stored).includes("access-vault.example.test"), false);
});

test("TrustedSessionStorageArea restricts access to trusted contexts before first use and fails closed", async () => {
  const order: string[] = [];
  const inner = new MemoryStorageArea();
  const area: SessionAreaLike = {
    get: (keys) => {
      order.push("get");
      return inner.get(keys as never);
    },
    set: (items) => {
      order.push("set");
      return inner.set(items);
    },
    remove: (keys) => inner.remove(keys),
    setAccessLevel: async (options) => {
      order.push(`level:${options.accessLevel}`);
    },
  };
  const trusted = new TrustedSessionStorageArea(area);
  await trusted.set({ k: 1 });
  await trusted.get("k");
  assert.deepEqual(order, ["level:TRUSTED_CONTEXTS", "set", "get"]);

  const unsupported = new TrustedSessionStorageArea({
    get: (keys) => inner.get(keys as never),
    set: (items) => inner.set(items),
    remove: (keys) => inner.remove(keys),
  });
  await assert.rejects(() => unsupported.set({ secret: "x" }), VaultError);
  await assert.rejects(() => unsupported.get("k"), VaultError);
  await unsupported.remove("k");

  let attempts = 0;
  const flaky = new TrustedSessionStorageArea({
    get: (keys) => inner.get(keys as never),
    set: (items) => inner.set(items),
    remove: (keys) => inner.remove(keys),
    setAccessLevel: async () => {
      attempts += 1;
      if (attempts === 1) {
        throw new Error("denied");
      }
    },
  });
  await assert.rejects(() => flaky.set({ secret: "x" }));
  assert.equal(inner.data.has("secret"), false);
  await flaky.set({ secret: "x" });
  assert.equal(inner.data.get("secret"), "x");
});

test("remember-device token is kept per account and cleared on sign-out", async () => {
  const ctx = await setup([
    { host: "vault.example.test", email: "alice@example.com", requireTwoFactor: true },
    { host: "other.example.test", email: "bob@example.com", requireTwoFactor: true },
  ]);
  const vault = ctx.make();
  const alice = {
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  };
  const bob = {
    baseUrl: "https://other.example.test",
    email: "bob@example.com",
    masterPassword: PASSWORD,
  };

  const challenge = await vault.signIn(alice);
  assert.equal(challenge.status, "twoFactorRequired");
  const first = await vault.signIn({
    ...alice,
    twoFactor: { provider: 0, token: "654321", remember: true },
  });
  assert.equal(first.status, "unlocked");
  const remembered = ctx.localStorage.data.get(REMEMBER_KEY) as Record<string, string>;
  assert.deepEqual(Object.keys(remembered), ["https://vault.example.test|alice@example.com"]);

  await vault.lock();
  const viaRemember = await vault.signIn(alice);
  assert.equal(viaRemember.status, "unlocked");
  const last = ctx.server.tokenRequests.at(-1)!;
  assert.equal(last.provider, "5");
  assert.equal(last.twoFactorToken, "remember-vault.example.test");

  const bobFirst = await vault.signIn(bob);
  assert.equal(bobFirst.status, "twoFactorRequired");
  assert.equal(ctx.server.tokenRequests.at(-1)!.twoFactorToken, null);

  await vault.signOut();
  assert.equal(ctx.localStorage.data.has(REMEMBER_KEY), false);
  const afterSignOut = await vault.signIn(alice);
  assert.equal(afterSignOut.status, "twoFactorRequired");
  assert.equal(ctx.server.tokenRequests.at(-1)!.twoFactorToken, null);
});

test("a sync that finishes after sign-out or an account switch is discarded", async () => {
  let release: () => void = () => {};
  let gate = Promise.resolve();
  const ctx = await setup(
    [
      { host: "vault.example.test", email: "alice@example.com" },
      { host: "other.example.test", email: "bob@example.com" },
    ],
    { syncGate: () => gate },
  );
  const alice = {
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  };
  const bob = {
    baseUrl: "https://other.example.test",
    email: "bob@example.com",
    masterPassword: PASSWORD,
  };
  const vault = ctx.make();
  await vault.signIn(alice);

  gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const pending = vault.sync();
  const settled = pending.then(
    () => "resolved",
    (error: unknown) => (error instanceof VaultError ? error.code : "other"),
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  await vault.signOut();
  release();
  assert.notEqual(await settled, "resolved");
  assert.equal((await vault.getStatus()).status, "signedOut");
  assert.equal(ctx.localStorage.data.has(ACCOUNT_KEY), false);
  assert.equal(ctx.localStorage.data.has(CACHE_KEY), false);

  await vault.signIn(alice);
  gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  const pendingSwitch = vault.sync();
  const switchSettled = pendingSwitch.then(
    () => "resolved",
    () => "rejected",
  );
  await new Promise((resolve) => setTimeout(resolve, 20));
  await vault.signOut();
  await vault.signIn(bob);
  release();
  assert.equal(await switchSettled, "rejected");
  const account = ctx.localStorage.data.get(ACCOUNT_KEY) as { email: string; baseUrl: string };
  assert.equal(account.email, "bob@example.com");
  assert.equal(account.baseUrl, "https://other.example.test");
  assert.equal(ctx.localStorage.data.has(CACHE_KEY), false);

  gate = Promise.resolve();
  const fresh = await vault.sync();
  assert.equal(fresh.ciphers, 0);
});

test("verifyMasterPassword accepts the master password and rejects others without leaking them", async () => {
  const ctx = await setup([{ host: "vault.example.test", email: "alice@example.com" }]);
  const vault = ctx.make();
  await assert.rejects(
    () => vault.verifyMasterPassword(PASSWORD),
    (err: unknown) => err instanceof VaultError && err.code === "notSignedIn",
  );
  await vault.signIn({
    baseUrl: "https://vault.example.test",
    email: "alice@example.com",
    masterPassword: PASSWORD,
  });

  await vault.verifyMasterPassword(PASSWORD);

  const wrong = "WRONG_MASTER_PASSWORD_CANARY";
  await assert.rejects(
    () => vault.verifyMasterPassword(wrong),
    (err: unknown) => {
      assert.ok(err instanceof VaultError);
      assert.equal(err.code, "authFailed");
      assert.equal(err.message.includes(wrong), false);
      return true;
    },
  );
  await assert.rejects(
    () => vault.verifyMasterPassword(""),
    (err: unknown) => err instanceof VaultError && err.code === "invalidRequest",
  );
  assert.equal((await vault.getStatus()).status, "unlocked");
});

async function legacyBlob(userKeyB64: string, payload: unknown) {
  const raw = base64ToBytes(userKeyB64);
  const key = await globalThis.crypto.subtle.importKey(
    "raw",
    raw.slice(0, 32),
    { name: "AES-GCM" },
    false,
    ["encrypt"],
  );
  const iv = new Uint8Array(12);
  globalThis.crypto.getRandomValues(iv);
  const ct = await globalThis.crypto.subtle.encrypt(
    { name: "AES-GCM", iv },
    key,
    new TextEncoder().encode(JSON.stringify(payload)),
  );
  return {
    ivB64: Buffer.from(iv).toString("base64"),
    ctB64: Buffer.from(new Uint8Array(ct)).toString("base64"),
  };
}

const LEGACY_SIGN_IN = {
  baseUrl: "https://vault.example.test",
  email: "alice@example.com",
  masterPassword: PASSWORD,
};

async function legacySetup(blobFor: (userKeyB64: string) => Promise<unknown>) {
  const ctx = await setup([{ host: "vault.example.test", email: "alice@example.com" }]);
  const { userKeyB64 } = ctx.fixtures.get("alice@example.com")!;
  const vault = ctx.make();
  await vault.signIn(LEGACY_SIGN_IN);
  await ctx.localStorage.set({ [TOKENS_KEY]: await blobFor(userKeyB64) });
  return ctx;
}

test("a legacy token blob is migrated to the HKDF format on password unlock", async () => {
  const ctx = await legacySetup((key) =>
    legacyBlob(key, { accessToken: "access-vault.example.test", refreshToken: "r" }),
  );
  const vault = ctx.make();
  await vault.lock();
  await vault.unlockWithPassword(PASSWORD);
  const stored = ctx.localStorage.data.get(TOKENS_KEY) as { saltB64?: string };
  assert.ok(stored.saltB64);
  assert.equal((await vault.getStatus()).status, "unlocked");
  await vault.sync();
});

test("a legacy token blob is migrated to the HKDF format on session restore", async () => {
  const ctx = await legacySetup((key) =>
    legacyBlob(key, { accessToken: "access-vault.example.test", refreshToken: "r" }),
  );
  const restarted = ctx.make();
  assert.equal((await restarted.getStatus()).status, "unlocked");
  const stored = ctx.localStorage.data.get(TOKENS_KEY) as { saltB64?: string };
  assert.ok(stored.saltB64);
  await restarted.sync();
});

test("an undecryptable legacy token blob leads to sign-in required, not an unlocked vault", async () => {
  const ctx = await legacySetup(async () => ({ ivB64: "AAAAAAAAAAAAAAAA", ctB64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }));
  const vault = ctx.make();
  await vault.lock();
  await assert.rejects(
    () => vault.unlockWithPassword(PASSWORD),
    (error: unknown) => error instanceof VaultError && error.code === "notSignedIn",
  );
  assert.equal((await vault.getStatus()).status, "signedOut");
  assert.equal(ctx.localStorage.data.has(TOKENS_KEY), false);
  assert.equal(ctx.localStorage.data.has(ACCOUNT_KEY), false);
});

test("an undecryptable legacy token blob found on session restore signs the account out", async () => {
  const ctx = await legacySetup(async () => ({ ivB64: "AAAAAAAAAAAAAAAA", ctB64: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" }));
  const restarted = ctx.make();
  assert.equal((await restarted.getStatus()).status, "signedOut");
  assert.equal(ctx.localStorage.data.has(TOKENS_KEY), false);
});
