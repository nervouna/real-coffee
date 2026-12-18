import assert from "node:assert/strict";
import crypto from "node:crypto";
import test from "node:test";
import { installWebAuthnInterceptor } from "../src/content/webauthnMain.ts";
import { WebAuthnBridge } from "../src/content/webauthnBridge.ts";
import { PasskeyPrompt } from "../src/content/passkeyPrompt.ts";
import { VaultRouter } from "../src/background/vaultRouter.ts";
import { NativeClient } from "../src/bridge/nativeClient.ts";
import { StandaloneVault } from "../src/vault/standaloneVault.ts";
import { SettingsStore } from "../src/vault/storage.ts";
import { WasmClient } from "../src/wasm/client.ts";
import type { RuntimeRequest, RuntimeResponseFor } from "../src/shared/messages.ts";
import type {
  PasskeyAssertResult,
  PasskeyCreateResult,
  PasskeySummary,
  VaultItemSummary,
  VaultStatus,
} from "../src/shared/types.ts";
import {
  WEBAUTHN_BRIDGE_CHANNEL,
  base64UrlToArrayBuffer,
  bufferSourceToBase64Url,
  bytesToBase64Url,
} from "../src/shared/webauthn.ts";
import { MemoryStorageArea, MockAlarms, readBuiltWasmBytes } from "./testHelpers.ts";
import { FakeNativeHostFactory, unavailableNativeHost } from "./fakeNativeHost.ts";
import {
  MockDocument,
  MockKeyboardEvent,
  installDomGlobals,
  userClick,
} from "./content/domShim.ts";

class MockWindowChannel {
  readonly location: { href: string; origin: string; hostname: string };
  top: MockWindowChannel;
  self: MockWindowChannel;
  private readonly listeners = new Set<(event: { source: unknown; data: unknown }) => void>();

  constructor(origin = "https://app.example.com", hostname = "app.example.com") {
    this.location = { href: `${origin}/login`, origin, hostname };
    this.top = this;
    this.self = this;
  }

  addEventListener(
    type: string,
    fn: (event: { source: unknown; data: unknown }) => void,
  ): void {
    if (type === "message") {
      this.listeners.add(fn);
    }
  }

  removeEventListener(
    type: string,
    fn: (event: { source: unknown; data: unknown }) => void,
  ): void {
    if (type === "message") {
      this.listeners.delete(fn);
    }
  }

  postMessage(data: unknown, _targetOrigin?: string): void {
    const cloned = structuredClone(data);
    queueMicrotask(() => {
      for (const listener of [...this.listeners]) {
        listener({ source: this, data: cloned });
      }
    });
  }
}

function makeStatus(overrides: Partial<VaultStatus> = {}): VaultStatus {
  return {
    status: "unlocked",
    transport: "native",
    nativeAvailable: true,
    email: "alice@example.com",
    baseUrl: "https://vault.example",
    canUnlockWithBiometrics: true,
    lastSyncAt: null,
    version: "0.1.0",
    ...overrides,
  };
}

function makeLoginSummary(id: string, name: string, username: string | null): VaultItemSummary {
  return {
    id,
    name,
    cipherType: "login",
    folderId: null,
    favorite: false,
    reprompt: null,
    username,
    subtitle: null,
    uris: [{ uri: "https://app.example.com", matchType: null }],
    hasTotp: false,
    score: 100,
    domainMatched: true,
    matchedFields: ["domainContext"],
  };
}

async function waitForShadowMatch(
  prompt: PasskeyPrompt,
  predicate: (shadow: ShadowRoot) => boolean,
): Promise<ShadowRoot> {
  for (let i = 0; i < 40; i += 1) {
    const shadow = prompt.getShadowRoot();
    if (shadow && predicate(shadow)) {
      return shadow;
    }
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  throw new Error("Timed out waiting for Shadow DOM prompt state");
}

test("webauthnMain passes non-publicKey and conditional mediation through to native WebAuthn and falls back when bridge is absent", async () => {
  const win = new MockWindowChannel("https://example.com", "example.com");
  const nativeCreateCalls: unknown[] = [];
  const nativeGetCalls: unknown[] = [];
  const nativeCred = { id: "native-cred-id", type: "public-key" } as unknown as Credential;

  const nav = {
    credentials: {
      async create(options?: CredentialCreationOptions): Promise<Credential | null> {
        nativeCreateCalls.push(options);
        return nativeCred;
      },
      async get(options?: CredentialRequestOptions): Promise<Credential | null> {
        nativeGetCalls.push(options);
        return nativeCred;
      },
    },
  };

  const handle = installWebAuthnInterceptor({
    win: win as unknown as Window,
    nav: nav as unknown as Navigator,
    ackTimeoutMs: 15,
  });

  try {
    const pwRes = await nav.credentials.create({
      federated: { provider: "https://idp.example" },
    } as unknown as CredentialCreationOptions);
    assert.equal(pwRes, nativeCred);
    assert.equal(nativeCreateCalls.length, 1);

    const conditionalRes = await nav.credentials.get({
      mediation: "conditional",
      publicKey: {
        challenge: new Uint8Array([1, 2, 3, 4]),
        rpId: "example.com",
      },
    });
    assert.equal(conditionalRes, nativeCred);
    assert.equal(nativeGetCalls.length, 1);

    const noBridgeFallback = await nav.credentials.get({
      publicKey: {
        challenge: new Uint8Array([5, 6, 7, 8]),
        rpId: "example.com",
      },
    });
    assert.equal(noBridgeFallback, nativeCred);
    assert.equal(nativeGetCalls.length, 2);
  } finally {
    handle.uninstall();
  }
});

test("webauthnMain respects AbortSignal before and during active WebAuthn ceremony", async () => {
  const win = new MockWindowChannel("https://example.com", "example.com");
  const nativeGetCalls: unknown[] = [];
  const nav = {
    credentials: {
      async create(): Promise<Credential | null> {
        return null;
      },
      async get(options?: CredentialRequestOptions): Promise<Credential | null> {
        nativeGetCalls.push(options);
        return null;
      },
    },
  };

  const handle = installWebAuthnInterceptor({
    win: win as unknown as Window,
    nav: nav as unknown as Navigator,
    ackTimeoutMs: 50,
  });

  try {
    const preAborted = new AbortController();
    preAborted.abort();
    await assert.rejects(
      () =>
        nav.credentials.get({
          signal: preAborted.signal,
          publicKey: {
            challenge: new Uint8Array([1, 2, 3]),
            rpId: "example.com",
          },
        }),
      (err: unknown) => (err as { name?: string })?.name === "AbortError",
    );
    assert.equal(nativeGetCalls.length, 0);

    const restore = installDomGlobals();
    try {
      const doc = new MockDocument();
      const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
      const bridge = new WebAuthnBridge({
        win: win as unknown as Window,
        doc: doc as unknown as Document,
        prompt,
        sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
          request: Extract<RuntimeRequest, { type: K }>,
        ): Promise<RuntimeResponseFor<K>> => {
          const req = request as RuntimeRequest;
          if (req.type === "vault:getStatus") {
            return { ok: true, result: makeStatus() } as unknown as RuntimeResponseFor<K>;
          }
          if (req.type === "vault:listPasskeysForRp") {
            return {
              ok: true,
              result: {
                passkeys: [
                  {
                    itemId: "item-1",
                    itemName: "Example",
                    username: "alice@example.com",
                    credentialId: "Y3JlZC0x",
                    vaultCredentialId: "cred-1",
                    rpId: "example.com",
                    rpName: "Example",
                    userName: "alice@example.com",
                    userDisplayName: "Alice",
                    creationDate: "2026-05-01T00:00:00Z",
                    discoverable: true,
                    credentialIndex: 0,
                  },
                ],
              },
            } as unknown as RuntimeResponseFor<K>;
          }
          throw new Error(`Unexpected request ${req.type}`);
        },
      });
      bridge.attach();

      const inFlightAbort = new AbortController();
      const pending = nav.credentials.get({
        signal: inFlightAbort.signal,
        publicKey: {
          challenge: new Uint8Array([9, 8, 7]),
          rpId: "example.com",
        },
      });

      await waitForShadowMatch(prompt, (s) => s.textContent.includes("Choose a passkey"));
      inFlightAbort.abort();

      await assert.rejects(
        () => pending,
        (err: unknown) => (err as { name?: string })?.name === "AbortError",
      );
      assert.equal(prompt.isOpen(), false);
      assert.equal(nativeGetCalls.length, 0);
      bridge.destroy();
    } finally {
      restore();
    }
  } finally {
    handle.uninstall();
  }
});

test("MAIN-world interception + Shadow DOM prompt handles Touch ID unlock, passkey selection, assertion, and fallback in Desktop Bridge mode", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    doc.location.href = "https://app.example.com/login";
    doc.location.origin = "https://app.example.com";
    doc.location.hostname = "app.example.com";
    const win = new MockWindowChannel("https://app.example.com", "app.example.com");

    const calledMethods: string[] = [];
    let nativeFallbackCount = 0;
    const nativeFallbackCred = { id: "native-fallback", type: "public-key" } as unknown as Credential;

    const nav = {
      credentials: {
        async create(_options?: CredentialCreationOptions): Promise<Credential | null> {
          return nativeFallbackCred;
        },
        async get(_options?: CredentialRequestOptions): Promise<Credential | null> {
          nativeFallbackCount += 1;
          return nativeFallbackCred;
        },
      },
    };

    const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
    const userKeyBytes = new Uint8Array(64).fill(3);
    const userKeyB64 = Buffer.from(userKeyBytes).toString("base64");
    const createdWasm = await wasm.createPasskey({
      userKey: userKeyB64,
      rpId: "example.com",
      rpName: "Example",
      userHandle: Buffer.from("alice-handle").toString("base64url"),
      userName: "alice@example.com",
      userDisplayName: "Alice",
      challenge: Buffer.from("setup-challenge").toString("base64url"),
      origin: "https://example.com",
      pubKeyCredParams: [-7],
      nowUnixSecs: 1770000000,
    });

    const passkeySummary: PasskeySummary = {
      itemId: "native-pk-item",
      itemName: "Example Corp",
      username: "alice@example.com",
      credentialId: createdWasm.rawId,
      vaultCredentialId: createdWasm.credential.credentialId ?? null,
      rpId: "example.com",
      rpName: "Example",
      userName: "alice@example.com",
      userDisplayName: "Alice",
      creationDate: "2026-05-01T00:00:00Z",
      discoverable: true,
      credentialIndex: 0,
    };

    const nativeHosts = new FakeNativeHostFactory({
      items: [
        {
          id: "native-pk-item",
          organizationId: null,
          folderId: null,
          cipherType: "login",
          name: "Example Corp",
          notes: null,
          favorite: false,
          reprompt: null,
          fields: [],
          login: { username: "alice@example.com", password: null, totp: null, uris: [] },
          secureNote: null,
          card: null,
          identity: null,
          revisionDate: null,
          creationDate: null,
          deletedDate: null,
        },
      ],
      handlers: {
        passkey_list: () => ({ passkeys: [passkeySummary] }),
        passkey_assert: async (frame) => {
          const params = frame.params as {
            rpId: string;
            challenge: string;
            origin: string;
            crossOrigin?: boolean;
          };
          assert.equal(params.origin, "https://app.example.com");
          const asserted = await wasm.assertPasskey({
            credential: createdWasm.credential,
            rpId: params.rpId,
            challenge: params.challenge,
            origin: params.origin,
            crossOrigin: params.crossOrigin,
          });
          const res: PasskeyAssertResult = {
            itemId: "native-pk-item",
            itemName: "Example Corp",
            id: asserted.id,
            rawId: asserted.rawId,
            clientDataJson: asserted.clientDataJson,
            authenticatorData: asserted.authenticatorData,
            signature: asserted.signature,
            userHandle: asserted.userHandle ?? null,
            counterUpdated: asserted.counterUpdated,
          };
          return res;
        },
      },
    });
    const settingsStore = new SettingsStore(new MemoryStorageArea());
    await settingsStore.save({ transportPreference: "native" });
    const extensionId = "extensionidextensionidextension";
    const router = new VaultRouter({
      nativeClient: new NativeClient({ connectNative: nativeHosts.connect }),
      standaloneVault: { lock: async () => ({ status: "signedOut" }) } as unknown as StandaloneVault,
      wasmClient: wasm,
      settingsStore,
      alarms: new MockAlarms(),
      runtimeIdentity: { id: extensionId, baseUrl: `chrome-extension://${extensionId}/` },
    });
    const pageSender = {
      id: extensionId,
      url: "https://app.example.com/login",
      origin: "https://app.example.com",
      frameId: 0,
      tab: { id: 3 },
    };

    const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
    const bridge = new WebAuthnBridge({
      win: win as unknown as Window,
      doc: doc as unknown as Document,
      prompt,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        calledMethods.push(request.type);
        return (await router.handleRuntimeMessage(request, pageSender)) as RuntimeResponseFor<K>;
      },
    });
    bridge.attach();

    const interceptor = installWebAuthnInterceptor({
      win: win as unknown as Window,
      nav: nav as unknown as Navigator,
      ackTimeoutMs: 50,
    });

    try {
      const challengeBytes = crypto.randomBytes(32);
      const assertionPromise = nav.credentials.get({
        publicKey: {
          challenge: challengeBytes,
          rpId: "example.com",
          allowCredentials: [{ type: "public-key", id: base64UrlToArrayBuffer(createdWasm.rawId) }],
          userVerification: "required",
        },
      });

      const lockedShadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Unlock with Touch ID"),
      );
      assert.equal(prompt.getHostElement()?.shadowRoot, null);
      const touchIdBtn = lockedShadow.querySelector('[data-action="unlock-biometrics"]') as HTMLElement | null;
      assert.ok(touchIdBtn);
      userClick(touchIdBtn);

      const chooserShadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Choose a passkey"),
      );
      assert.ok(chooserShadow.textContent.includes("Example Corp"));
      assert.ok(chooserShadow.textContent.includes("alice@example.com"));
      const confirmBtn = chooserShadow.querySelector('[data-action="confirm"]') as HTMLElement | null;
      assert.ok(confirmBtn);
      userClick(confirmBtn);

      const cred = (await assertionPromise) as PublicKeyCredential;
      assert.equal(cred.id, createdWasm.rawId);
      assert.equal(cred.type, "public-key");
      assert.equal(cred.authenticatorAttachment, "platform");
      const assertionResp = cred.response as AuthenticatorAssertionResponse;
      const clientData = JSON.parse(Buffer.from(assertionResp.clientDataJSON).toString("utf8")) as {
        type: string;
        challenge: string;
        origin: string;
      };
      assert.equal(clientData.type, "webauthn.get");
      assert.equal(clientData.challenge, bytesToBase64Url(challengeBytes));
      assert.equal(clientData.origin, "https://app.example.com");

      const verifyRes = await wasm.verifyPasskeySignature({
        publicKeyCose: createdWasm.publicKeyCose,
        authenticatorData: bufferSourceToBase64Url(assertionResp.authenticatorData),
        clientDataJson: bufferSourceToBase64Url(assertionResp.clientDataJSON),
        signature: bufferSourceToBase64Url(assertionResp.signature),
      });
      assert.equal(verifyRes.valid, true);
      assert.equal(nativeFallbackCount, 0);
      assert.ok(calledMethods.includes("vault:unlockWithBiometrics"));
      assert.equal(nativeHosts.hosts.length, 1);

      const declinedPromise = nav.credentials.get({
        publicKey: {
          challenge: crypto.randomBytes(16),
          rpId: "example.com",
        },
      });
      const secondChooser = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Choose a passkey"),
      );
      const fallbackBtn = secondChooser.querySelector('[data-action="fallback"]') as HTMLElement | null;
      assert.ok(fallbackBtn);
      userClick(fallbackBtn);

      const fallbackRes = await declinedPromise;
      assert.equal(fallbackRes, nativeFallbackCred);
      assert.equal(nativeFallbackCount, 1);
    } finally {
      interceptor.uninstall();
      bridge.destroy();
    }
  } finally {
    restore();
  }
});

test("MAIN-world create + WASM VaultRouter fulfills passkey registration onto existing or new login item and falls back when declined", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    doc.location.href = "https://example.com/signup";
    doc.location.origin = "https://example.com";
    doc.location.hostname = "example.com";
    const win = new MockWindowChannel("https://example.com", "example.com");

    const wasm = await WasmClient.fromBytes(readBuiltWasmBytes());
    const localStorage = new MemoryStorageArea();
    const sessionStorage = new MemoryStorageArea();
    const settingsStore = new SettingsStore(localStorage);

    const email = "wasm-webauthn@example.com";
    const masterPassword = "Wasm-WebAuthn-Password!26";
    const proof = await wasm.deriveLoginProof({
      email,
      masterPassword,
      kdf: { type: "pbkdf2", iterations: 5000 },
    });
    const userKeyB64 = Buffer.from(new Uint8Array(64).fill(5)).toString("base64");
    const protectedKey = (
      await wasm.unlockWithKeys({ userKey: userKeyB64, wrappingKey: proof.stretchedKey })
    ).wrappedUserKey!;

    const existingReq = (
      await wasm.encryptNewItem({
        userKey: userKeyB64,
        item: {
          cipherType: 1,
          name: "Existing Example Login",
          login: {
            username: "bob@example.com",
            password: "bob-password-1",
            uris: [{ uri: "https://example.com", matchType: 0 }],
          },
        },
      })
    ).cipherRequest;

    const ciphers: Array<Record<string, unknown>> = [
      {
        object: "cipher",
        id: "cipher-existing-bob",
        type: existingReq.type,
        name: existingReq.name,
        favorite: false,
        login: existingReq.login,
        revisionDate: "2026-05-01T00:00:00Z",
      },
    ];
    let createdCount = 0;

    const mockFetch: typeof fetch = async (input, init) => {
      const url = typeof input === "string" ? input : input.toString();
      const method = init?.method ?? "GET";
      const bodyText = typeof init?.body === "string" ? init.body : "";
      if (url === "https://vault.webauthn.test/identity/accounts/prelogin") {
        return new Response(JSON.stringify({ kdf: 0, kdfIterations: 5000 }), { status: 200 });
      }
      if (url === "https://vault.webauthn.test/identity/connect/token") {
        return new Response(
          JSON.stringify({
            access_token: "wa-tok-1",
            token_type: "Bearer",
            expires_in: 3600,
            refresh_token: "wa-ref-1",
            Key: protectedKey,
          }),
          { status: 200 },
        );
      }
      if (url === "https://vault.webauthn.test/api/sync" && method === "GET") {
        return new Response(
          JSON.stringify({
            object: "sync",
            profile: {
              object: "profile",
              id: "u-wa",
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
      if (url === "https://vault.webauthn.test/api/ciphers" && method === "POST") {
        const body = JSON.parse(bodyText) as Record<string, unknown>;
        const created = {
          object: "cipher",
          id: `cipher-created-${++createdCount}`,
          type: body.type,
          name: body.name,
          favorite: body.favorite ?? false,
          login: body.login ?? null,
          revisionDate: "2026-05-02T00:00:00Z",
        };
        ciphers.push(created);
        return new Response(JSON.stringify(created), { status: 200 });
      }
      if (url.startsWith("https://vault.webauthn.test/api/ciphers/") && method === "PUT") {
        const id = url.split("/").pop()!;
        const body = JSON.parse(bodyText) as Record<string, unknown>;
        const idx = ciphers.findIndex((c) => c.id === id);
        const updated = { ...ciphers[idx], ...body, id, revisionDate: "2026-05-03T00:00:00Z" };
        ciphers[idx] = updated;
        return new Response(JSON.stringify(updated), { status: 200 });
      }
      return new Response("Not found", { status: 404 });
    };

    const standalone = new StandaloneVault({
      wasm,
      localStorage,
      sessionStorage,
      fetchImpl: mockFetch,
    });
    await standalone.signIn({
      baseUrl: "https://vault.webauthn.test",
      email,
      masterPassword,
    });
    await standalone.sync();

    const router = new VaultRouter({
      nativeClient: new NativeClient({ connectNative: unavailableNativeHost() }),
      standaloneVault: standalone,
      wasmClient: wasm,
      settingsStore,
      alarms: new MockAlarms(),
      runtimeIdentity: { id: "extensionidextensionidextension", baseUrl: "chrome-extension://extensionidextensionidextension/" },
    });

    let nativeCreateFallbackCount = 0;
    const nativeFallbackCred = { id: "native-create-fallback", type: "public-key" } as unknown as Credential;
    const nav = {
      credentials: {
        async create(_options?: CredentialCreationOptions): Promise<Credential | null> {
          nativeCreateFallbackCount += 1;
          return nativeFallbackCred;
        },
        async get(_options?: CredentialRequestOptions): Promise<Credential | null> {
          return null;
        },
      },
    };

    const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
    const bridge = new WebAuthnBridge({
      win: win as unknown as Window,
      doc: doc as unknown as Document,
      prompt,
      sendRuntimeMessage: (req) =>
        router.handleRuntimeMessage(req, {
          id: "extensionidextensionidextension",
          url: "https://example.com/signup",
          origin: "https://example.com",
          frameId: 0,
          tab: { id: 1 },
        }),
    });
    bridge.attach();

    const interceptor = installWebAuthnInterceptor({
      win: win as unknown as Window,
      nav: nav as unknown as Navigator,
      ackTimeoutMs: 50,
    });

    try {
      const challenge = crypto.randomBytes(32);
      const userId = crypto.randomBytes(16);
      const createPromise = nav.credentials.create({
        publicKey: {
          rp: { id: "example.com", name: "Example Service" },
          user: {
            id: userId,
            name: "bob@example.com",
            displayName: "Bob",
          },
          challenge,
          pubKeyCredParams: [
            { type: "public-key", alg: -7 },
            { type: "public-key", alg: -257 },
          ],
          authenticatorSelection: {
            residentKey: "required",
            userVerification: "preferred",
          },
          extensions: { credProps: true },
        },
      });

      const createShadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Save passkey to Real Coffee?"),
      );
      assert.ok(createShadow.textContent.includes("Existing Example Login"));
      const attachRadio = createShadow.querySelector('[data-target-id="cipher-existing-bob"]') as HTMLElement | null;
      assert.ok(attachRadio);
      assert.equal(attachRadio.getAttribute("aria-checked"), "true");

      const saveBtn = createShadow.querySelector('[data-action="confirm"]') as HTMLElement | null;
      assert.ok(saveBtn);
      userClick(saveBtn);

      const createdCred = (await createPromise) as PublicKeyCredential;
      assert.equal(createdCred.type, "public-key");
      assert.equal(createdCred.authenticatorAttachment, "platform");
      assert.deepEqual(createdCred.getClientExtensionResults(), { credProps: { rk: true } });
      const attResp = createdCred.response as AuthenticatorAttestationResponse;
      assert.deepEqual(attResp.getTransports(), ["internal"]);
      assert.equal(attResp.getPublicKeyAlgorithm(), -7);
      assert.ok(attResp.getPublicKey() instanceof ArrayBuffer);
      assert.ok(attResp.getAuthenticatorData() instanceof ArrayBuffer);

      const updatedBob = await standalone.getItem("cipher-existing-bob");
      assert.equal(updatedBob.login?.fido2Credentials?.length, 1);
      assert.equal(updatedBob.login?.password, "bob-password-1");

      const declinedPromise = nav.credentials.create({
        publicKey: {
          rp: { id: "example.com", name: "Example Service" },
          user: { id: crypto.randomBytes(16), name: "other@example.com", displayName: "Other" },
          challenge: crypto.randomBytes(16),
          pubKeyCredParams: [{ type: "public-key", alg: -7 }],
        },
      });
      const secondCreateShadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Save passkey to Real Coffee?"),
      );
      doc.dispatchEvent(new MockKeyboardEvent("keydown", { key: "Escape", bubbles: true, isTrusted: true }));
      assert.ok(secondCreateShadow);
      const fallbackResult = await declinedPromise;
      assert.equal(fallbackResult, nativeFallbackCred);
      assert.equal(nativeCreateFallbackCount, 1);

      await assert.rejects(
        () =>
          nav.credentials.create({
            publicKey: {
              rp: { id: "example.com", name: "Example Service" },
              user: { id: userId, name: "bob@example.com", displayName: "Bob" },
              challenge: crypto.randomBytes(16),
              pubKeyCredParams: [{ type: "public-key", alg: -7 }],
              excludeCredentials: [{ type: "public-key", id: base64UrlToArrayBuffer(createdCred.id) }],
            },
          }),
        (err: unknown) => (err as { name?: string })?.name === "InvalidStateError",
      );
      assert.equal(nativeCreateFallbackCount, 1);
    } finally {
      interceptor.uninstall();
      bridge.destroy();
    }
  } finally {
    restore();
  }
});

test("Standalone WASM locked state prompts to retry after unlock and signedOut falls back cleanly", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    const win = new MockWindowChannel("https://example.com", "example.com");
    let currentStatus: VaultStatus = makeStatus({
      status: "locked",
      transport: "wasm",
      nativeAvailable: false,
      canUnlockWithBiometrics: false,
    });
    let nativeFallbackCalls = 0;
    const nativeCred = { id: "native-signed-out", type: "public-key" } as unknown as Credential;

    const nav = {
      credentials: {
        async create(_options?: CredentialCreationOptions): Promise<Credential | null> {
          nativeFallbackCalls += 1;
          return nativeCred;
        },
        async get(_options?: CredentialRequestOptions): Promise<Credential | null> {
          nativeFallbackCalls += 1;
          return nativeCred;
        },
      },
    };

    const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
    const bridge = new WebAuthnBridge({
      win: win as unknown as Window,
      doc: doc as unknown as Document,
      prompt,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        if (req.type === "vault:getStatus") {
          return { ok: true, result: currentStatus } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listPasskeysForRp") {
          return { ok: true, result: { passkeys: [] } } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });
    bridge.attach();

    const interceptor = installWebAuthnInterceptor({
      win: win as unknown as Window,
      nav: nav as unknown as Navigator,
      ackTimeoutMs: 50,
    });

    try {
      const pendingGet = nav.credentials.get({
        publicKey: {
          challenge: new Uint8Array([1, 2, 3, 4]),
          rpId: "example.com",
        },
      });
      const lockedShadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Real Coffee Vault is Locked"),
      );
      currentStatus = makeStatus({
        status: "unlocked",
        transport: "wasm",
        nativeAvailable: false,
        canUnlockWithBiometrics: false,
      });
      const retryBtn = lockedShadow.querySelector('[data-action="retry"]') as HTMLElement | null;
      assert.ok(retryBtn);
      userClick(retryBtn);

      const afterRetry = await pendingGet;
      assert.equal(afterRetry, nativeCred);
      assert.equal(nativeFallbackCalls, 1);

      currentStatus = makeStatus({
        status: "signedOut",
        transport: "wasm",
        nativeAvailable: false,
        canUnlockWithBiometrics: false,
        email: null,
        baseUrl: null,
      });
      const signedOutRes = await nav.credentials.create({
        publicKey: {
          rp: { id: "example.com", name: "Example" },
          user: { id: new Uint8Array([1, 2]), name: "a@example.com", displayName: "A" },
          challenge: new Uint8Array([4, 5, 6]),
          pubKeyCredParams: [{ type: "public-key", alg: -7 }],
        },
      });
      assert.equal(signedOutRes, nativeCred);
      assert.equal(nativeFallbackCalls, 2);
    } finally {
      interceptor.uninstall();
      bridge.destroy();
    }
  } finally {
    restore();
  }
});

test("over the desktop bridge an unlocked vault asks the host to verify the user instead of falling back or asserting it", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    doc.location.href = "https://app.example.com/login";
    doc.location.origin = "https://app.example.com";
    doc.location.hostname = "app.example.com";
    const win = new MockWindowChannel("https://app.example.com", "app.example.com");
    const nativeHosts = new FakeNativeHostFactory({
      items: [
        {
          id: "pk-item",
          organizationId: null,
          folderId: null,
          cipherType: "login",
          name: "Example Corp",
          notes: null,
          favorite: false,
          reprompt: null,
          fields: [],
          login: {
            username: "alice@example.com",
            password: null,
            totp: null,
            uris: [{ uri: "https://app.example.com", matchType: null }],
          },
          secureNote: null,
          card: null,
          identity: null,
          revisionDate: null,
          creationDate: null,
          deletedDate: null,
        },
      ],
      handlers: {
        passkey_list: () => ({
          passkeys: [
            {
              itemId: "pk-item",
              itemName: "Example Corp",
              username: "alice@example.com",
              credentialId: "Y3JlZA",
              vaultCredentialId: null,
              rpId: "example.com",
              rpName: "Example",
              userName: "alice@example.com",
              userDisplayName: "Alice",
              creationDate: null,
              discoverable: true,
              credentialIndex: 0,
            },
          ],
        }),
        passkey_assert: () => ({ itemId: "pk-item", itemName: "Example Corp", id: "Y3JlZA" }),
        passkey_create: () => ({ itemId: "pk-item", itemName: "Example Corp", id: "bmV3" }),
      },
    });
    const nativeClient = new NativeClient({ connectNative: nativeHosts.connect });
    await nativeClient.unlockWithBiometrics();
    const settingsStore = new SettingsStore(new MemoryStorageArea());
    await settingsStore.save({ transportPreference: "native" });
    const extensionId = "extensionidextensionidextension";
    const router = new VaultRouter({
      nativeClient,
      standaloneVault: { lock: async () => ({ status: "signedOut" }) } as unknown as StandaloneVault,
      wasmClient: {} as WasmClient,
      settingsStore,
      alarms: new MockAlarms(),
      runtimeIdentity: { id: extensionId, baseUrl: `chrome-extension://${extensionId}/` },
    });
    const pageSender = {
      id: extensionId,
      url: "https://app.example.com/login",
      origin: "https://app.example.com",
      frameId: 0,
      tab: { id: 3 },
    };
    const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
    const bridge = new WebAuthnBridge({
      win: win as unknown as Window,
      doc: doc as unknown as Document,
      prompt,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> =>
        (await router.handleRuntimeMessage(request, pageSender)) as RuntimeResponseFor<K>,
    });
    bridge.attach();
    const responses: Array<{ requestId: string; outcome?: string }> = [];
    win.addEventListener("message", (event) => {
      const data = event.data as { direction?: string; kind?: string; requestId: string; outcome?: string };
      if (data.direction === "to-main" && data.kind === "response") {
        responses.push(data);
      }
    });
    const outcome = async (requestId: string, confirmText: string): Promise<string | undefined> => {
      const shadow = await waitForShadowMatch(prompt, (root) => root.textContent.includes(confirmText));
      const confirm = shadow.querySelector('[data-action="confirm"]') as HTMLElement | null;
      assert.ok(confirm);
      userClick(confirm);
      for (let i = 0; i < 40; i += 1) {
        const found = responses.find((entry) => entry.requestId === requestId);
        if (found) {
          return found.outcome;
        }
        await new Promise((resolve) => setTimeout(resolve, 5));
      }
      return undefined;
    };

    try {
      win.postMessage({
        channel: WEBAUTHN_BRIDGE_CHANNEL,
        direction: "to-isolated",
        requestId: "get-required",
        kind: "get",
        options: {
          rpId: "example.com",
          challenge: "Y2hhbGxlbmdl",
          allowCredentialIds: [],
          userVerification: "required",
        },
      });
      assert.equal(await outcome("get-required", "Choose a passkey"), "fulfilled");

      win.postMessage({
        channel: WEBAUTHN_BRIDGE_CHANNEL,
        direction: "to-isolated",
        requestId: "create-required",
        kind: "create",
        options: {
          rpId: "example.com",
          rpName: "Example",
          userHandle: "dXNlcg",
          userName: "alice@example.com",
          userDisplayName: "Alice",
          challenge: "Y2hhbGxlbmdl",
          pubKeyCredParams: [-7],
          discoverable: true,
          userVerification: "required",
          excludeCredentialIds: [],
          credPropsRequested: false,
        },
      });
      assert.equal(await outcome("create-required", "Save passkey to Real Coffee?"), "fulfilled");

      const ceremonies = nativeHosts.frames.filter(
        (frame) => frame.method === "passkey_assert" || frame.method === "passkey_create",
      );
      assert.deepEqual(
        ceremonies.map((frame) => [
          frame.method,
          frame.params?.userVerification,
          "userVerified" in (frame.params ?? {}),
        ]),
        [
          ["passkey_assert", "required", false],
          ["passkey_create", "required", false],
        ],
      );
    } finally {
      bridge.destroy();
    }
  } finally {
    restore();
  }
});

test("the create prompt offers a plain and a reprompt login from vault:listPasskeyTargets and saves onto the protected one", async () => {
  const restore = installDomGlobals();
  try {
    const doc = new MockDocument();
    doc.location.href = "https://app.example.com/signup";
    doc.location.origin = "https://app.example.com";
    doc.location.hostname = "app.example.com";
    const win = new MockWindowChannel("https://app.example.com", "app.example.com");
    const sent: RuntimeRequest[] = [];
    const guarded = { ...makeLoginSummary("guarded", "Guarded Login", "carol"), reprompt: 1 };
    const nativeFallbackCred = { id: "native-fallback", type: "public-key" } as unknown as Credential;
    const nav = {
      credentials: {
        async create(_options?: CredentialCreationOptions): Promise<Credential | null> {
          return nativeFallbackCred;
        },
        async get(_options?: CredentialRequestOptions): Promise<Credential | null> {
          return null;
        },
      },
    };
    const prompt = new PasskeyPrompt(doc as unknown as Document, { interactionDelayMs: 0 });
    const bridge = new WebAuthnBridge({
      win: win as unknown as Window,
      doc: doc as unknown as Document,
      prompt,
      sendRuntimeMessage: async <K extends RuntimeRequest["type"]>(
        request: Extract<RuntimeRequest, { type: K }>,
      ): Promise<RuntimeResponseFor<K>> => {
        const req = request as RuntimeRequest;
        sent.push(req);
        if (req.type === "vault:getStatus") {
          return { ok: true, result: makeStatus({ status: "unlocked" }) } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:listPasskeyTargets") {
          return {
            ok: true,
            result: { items: [makeLoginSummary("plain", "Plain Login", "bob"), guarded] },
          } as unknown as RuntimeResponseFor<K>;
        }
        if (req.type === "vault:createPasskey") {
          return {
            ok: true,
            result: {
              itemId: "guarded",
              itemName: "Guarded Login",
              id: "bmV3",
              rawId: "bmV3",
              clientDataJson: "e30",
              authenticatorData: "AQID",
              attestationObject: "oA",
              publicKeySpki: "AQID",
              algorithm: -7,
              transports: ["internal"],
            },
          } as unknown as RuntimeResponseFor<K>;
        }
        throw new Error(`Unexpected request ${req.type}`);
      },
    });
    bridge.attach();
    const interceptor = installWebAuthnInterceptor({
      win: win as unknown as Window,
      nav: nav as unknown as Navigator,
      ackTimeoutMs: 50,
    });
    try {
      void nav.credentials.create({
        publicKey: {
          rp: { id: "app.example.com", name: "App" },
          user: { id: crypto.randomBytes(16), name: "carol", displayName: "Carol" },
          challenge: crypto.randomBytes(32),
          pubKeyCredParams: [{ type: "public-key", alg: -7 }],
        },
      });
      const shadow = await waitForShadowMatch(prompt, (s) =>
        s.textContent.includes("Save passkey to Real Coffee?"),
      );
      assert.ok(shadow.querySelector('[data-target-id="plain"]'));
      const protectedRow = shadow.querySelector('[data-target-id="guarded"]') as HTMLElement | null;
      assert.ok(protectedRow);
      userClick(protectedRow);
      userClick(shadow.querySelector('[data-action="confirm"]') as HTMLElement);
      for (let i = 0; i < 40 && !sent.some((req) => req.type === "vault:createPasskey"); i += 1) {
        await new Promise((resolve) => setTimeout(resolve, 5));
      }
      const created = sent.find((req) => req.type === "vault:createPasskey");
      assert.ok(created);
      assert.equal(
        (created as { request: { targetItemId?: string | null } }).request.targetItemId,
        "guarded",
      );
      assert.equal(
        sent.some((req) => req.type === "vault:listItemsForUri"),
        false,
      );
    } finally {
      interceptor.uninstall();
      bridge.destroy();
    }
  } finally {
    restore();
  }
});
