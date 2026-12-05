import type { PasskeyAssertResult, PasskeyCreateResult } from "./types.ts";

export const WEBAUTHN_BRIDGE_CHANNEL = "real-coffee:webauthn";

export interface SerializedPasskeyCreateOptions {
  rpId: string;
  rpName: string | null;
  userHandle: string;
  userName: string;
  userDisplayName: string | null;
  challenge: string;
  pubKeyCredParams: number[];
  discoverable: boolean;
  userVerification: UserVerificationRequirement;
  excludeCredentialIds: string[];
  credPropsRequested: boolean;
}

export interface SerializedPasskeyGetOptions {
  rpId: string;
  challenge: string;
  allowCredentialIds: string[];
  userVerification: UserVerificationRequirement;
}

export type WebAuthnMainToIsolatedMessage =
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-isolated";
      requestId: string;
      kind: "create";
      options: SerializedPasskeyCreateOptions;
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-isolated";
      requestId: string;
      kind: "get";
      options: SerializedPasskeyGetOptions;
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-isolated";
      requestId: string;
      kind: "abort";
    };

export type WebAuthnIsolatedToMainMessage =
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-main";
      requestId: string;
      kind: "ack";
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-main";
      requestId: string;
      kind: "response";
      outcome: "fallback";
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-main";
      requestId: string;
      kind: "response";
      outcome: "error";
      errorName: string;
      message: string;
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-main";
      requestId: string;
      kind: "response";
      outcome: "fulfilled";
      operation: "create";
      result: PasskeyCreateResult;
      discoverable: boolean;
      credPropsRequested: boolean;
    }
  | {
      channel: typeof WEBAUTHN_BRIDGE_CHANNEL;
      direction: "to-main";
      requestId: string;
      kind: "response";
      outcome: "fulfilled";
      operation: "get";
      result: PasskeyAssertResult;
    };

export function bytesToBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 1) {
    binary += String.fromCharCode(bytes[i]!);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

export function bufferSourceToBase64Url(source: BufferSource): string {
  if (ArrayBuffer.isView(source)) {
    const view = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    return bytesToBase64Url(view);
  }
  return bytesToBase64Url(new Uint8Array(source));
}

export function base64UrlToBytes(encoded: string): Uint8Array {
  const clean = encoded.trim().replace(/-/g, "+").replace(/_/g, "/").replace(/=+$/g, "");
  const padded = clean.padEnd(clean.length + ((4 - (clean.length % 4)) % 4), "=");
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export function base64UrlToArrayBuffer(encoded: string): ArrayBuffer {
  const bytes = base64UrlToBytes(encoded);
  const copy = new Uint8Array(bytes.length);
  copy.set(bytes);
  return copy.buffer;
}

export function normalizeRpId(rpId: string): string {
  return rpId.trim().toLowerCase().replace(/\.+$/g, "");
}

export function normalizeUserVerification(
  value: UserVerificationRequirement | undefined,
): UserVerificationRequirement {
  return value === "required" || value === "discouraged" ? value : "preferred";
}

const MULTI_LABEL_PUBLIC_SUFFIXES: ReadonlySet<string> = new Set([
  "co.uk", "org.uk", "me.uk", "ltd.uk", "plc.uk", "net.uk", "sch.uk", "ac.uk", "gov.uk",
  "com.au", "net.au", "org.au", "edu.au", "gov.au", "id.au", "asn.au",
  "co.nz", "net.nz", "org.nz", "govt.nz", "ac.nz", "school.nz",
  "co.jp", "or.jp", "ne.jp", "ac.jp", "go.jp", "ad.jp", "ed.jp", "gr.jp", "lg.jp",
  "co.kr", "or.kr", "ne.kr", "go.kr", "ac.kr",
  "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
  "com.hk", "org.hk", "edu.hk", "gov.hk", "net.hk", "idv.hk",
  "com.tw", "org.tw", "edu.tw", "gov.tw", "net.tw", "idv.tw",
  "com.sg", "org.sg", "edu.sg", "gov.sg", "net.sg",
  "com.br", "net.br", "org.br", "gov.br", "edu.br",
  "com.mx", "org.mx", "gob.mx", "edu.mx", "net.mx",
  "com.ar", "org.ar", "gob.ar", "edu.ar", "net.ar",
  "co.in", "net.in", "org.in", "gov.in", "ac.in", "edu.in", "res.in", "firm.in", "gen.in", "ind.in",
  "co.za", "org.za", "net.za", "gov.za", "ac.za", "web.za",
  "co.il", "org.il", "net.il", "ac.il", "gov.il",
  "co.id", "or.id", "web.id", "ac.id", "go.id", "my.id",
  "co.th", "or.th", "ac.th", "go.th", "in.th",
  "com.my", "org.my", "net.my", "gov.my", "edu.my",
  "com.ph", "org.ph", "net.ph", "gov.ph", "edu.ph",
  "com.vn", "net.vn", "org.vn", "gov.vn", "edu.vn",
  "com.tr", "org.tr", "net.tr", "gov.tr", "edu.tr",
  "com.ru", "org.ru", "net.ru", "com.ua", "org.ua", "net.ua", "gov.ua",
  "com.pl", "org.pl", "net.pl", "com.es", "org.es", "nom.es",
  "com.pt", "org.pt", "com.gr", "org.gr", "com.eg", "org.eg",
  "com.sa", "org.sa", "com.pk", "org.pk", "com.ng", "org.ng",
  "com.co", "org.co", "net.co", "com.pe", "org.pe", "com.ve", "org.ve",
  "com.ec", "com.uy", "com.bo", "com.py", "com.do", "com.gt",
  "github.io", "gitlab.io", "pages.dev", "workers.dev", "netlify.app", "vercel.app",
  "herokuapp.com", "appspot.com", "web.app", "firebaseapp.com", "blogspot.com",
  "cloudfront.net", "azurewebsites.net", "s3.amazonaws.com", "myshopify.com",
  "wordpress.com", "fly.dev", "onrender.com", "glitch.me", "repl.co", "ngrok.io",
  "ngrok.app", "trycloudflare.com", "surge.sh", "now.sh", "pythonanywhere.com",
]);

export function isPublicSuffixRpId(rpId: string): boolean {
  if (!rpId.includes(".")) {
    return true;
  }
  return MULTI_LABEL_PUBLIC_SUFFIXES.has(rpId);
}

function canonicalAsciiHost(value: string): string | null {
  const trimmed = value.trim().toLowerCase().replace(/\.$/, "");
  if (trimmed.length === 0 || /[\s/?#@:\\[\]%]/.test(trimmed)) {
    return null;
  }
  if (trimmed.startsWith(".") || trimmed.includes("..")) {
    return null;
  }
  let hostname: string;
  try {
    hostname = new URL(`https://${trimmed}`).hostname;
  } catch {
    return null;
  }
  if (!/^[a-z0-9_-]+(\.[a-z0-9_-]+)*$/.test(hostname)) {
    return null;
  }
  if (/^[0-9]+(\.[0-9]+)*$/.test(hostname)) {
    return null;
  }
  return hostname;
}

export function validatedRpIdForOrigin(rpId: string, origin: string): string | null {
  const normalizedRpId = canonicalAsciiHost(rpId);
  if (!normalizedRpId) {
    return null;
  }
  let url: URL;
  try {
    url = new URL(origin.trim());
  } catch {
    return null;
  }
  const host = canonicalAsciiHost(url.hostname);
  if (!host) {
    return null;
  }
  const schemeAllowed =
    url.protocol === "https:" || (url.protocol === "http:" && host === "localhost");
  if (!schemeAllowed) {
    return null;
  }
  if (normalizedRpId === host) {
    return normalizedRpId;
  }
  if (!host.endsWith(`.${normalizedRpId}`) || isPublicSuffixRpId(normalizedRpId)) {
    return null;
  }
  return normalizedRpId;
}

export function createWebAuthnDomException(name: string, message: string): Error {
  if (typeof DOMException === "function") {
    return new DOMException(message, name);
  }
  const err = new Error(message);
  err.name = name;
  return err;
}

export function serializeCreateOptions(
  publicKey: PublicKeyCredentialCreationOptions,
  defaultRpId: string,
): SerializedPasskeyCreateOptions {
  const rpId = (publicKey.rp.id ?? defaultRpId).trim();
  const rpName = publicKey.rp.name?.trim() ? publicKey.rp.name.trim() : null;
  const userHandle = bufferSourceToBase64Url(publicKey.user.id);
  const userName = publicKey.user.name ?? "";
  const userDisplayName = publicKey.user.displayName?.trim()
    ? publicKey.user.displayName.trim()
    : null;
  const challenge = bufferSourceToBase64Url(publicKey.challenge);
  const pubKeyCredParams = (publicKey.pubKeyCredParams ?? [])
    .filter((param) => !param.type || param.type === "public-key")
    .map((param) => param.alg);

  const sel = publicKey.authenticatorSelection;
  const discoverable =
    sel?.residentKey === "discouraged" && sel.requireResidentKey !== true ? false : true;
  const userVerification = normalizeUserVerification(sel?.userVerification);

  const excludeCredentialIds = (publicKey.excludeCredentials ?? [])
    .filter((cred) => !cred.type || cred.type === "public-key")
    .map((cred) => bufferSourceToBase64Url(cred.id));

  const credPropsRequested = Boolean(
    (publicKey.extensions as { credProps?: boolean } | undefined)?.credProps,
  );

  return {
    rpId,
    rpName,
    userHandle,
    userName,
    userDisplayName,
    challenge,
    pubKeyCredParams,
    discoverable,
    userVerification,
    excludeCredentialIds,
    credPropsRequested,
  };
}

export function serializeGetOptions(
  publicKey: PublicKeyCredentialRequestOptions,
  defaultRpId: string,
): SerializedPasskeyGetOptions {
  const rpId = (publicKey.rpId ?? defaultRpId).trim();
  const challenge = bufferSourceToBase64Url(publicKey.challenge);
  const allowCredentialIds = (publicKey.allowCredentials ?? [])
    .filter((cred) => !cred.type || cred.type === "public-key")
    .map((cred) => bufferSourceToBase64Url(cred.id));
  const userVerification = normalizeUserVerification(publicKey.userVerification);

  return {
    rpId,
    challenge,
    allowCredentialIds,
    userVerification,
  };
}

function createWithProto<T extends object>(
  proto: object | undefined,
  descriptors: PropertyDescriptorMap,
): T {
  const target = proto ? Object.create(proto) : {};
  Object.defineProperties(target, descriptors);
  return target as T;
}

export function buildPublicKeyCreateCredential(
  result: PasskeyCreateResult,
  discoverable: boolean,
  credPropsRequested: boolean,
): PublicKeyCredential {
  const clientDataBuffer = base64UrlToArrayBuffer(result.clientDataJson);
  const attestationBuffer = base64UrlToArrayBuffer(result.attestationObject);
  const authDataBuffer = base64UrlToArrayBuffer(result.authenticatorData);
  const publicKeyBuffer = result.publicKeySpki ? base64UrlToArrayBuffer(result.publicKeySpki) : null;
  const rawIdBuffer = base64UrlToArrayBuffer(result.rawId);
  const transports = [...result.transports];
  const extensionResults: AuthenticationExtensionsClientOutputs = credPropsRequested
    ? { credProps: { rk: discoverable } }
    : {};

  const attestationProto =
    typeof AuthenticatorAttestationResponse !== "undefined"
      ? AuthenticatorAttestationResponse.prototype
      : undefined;

  const response = createWithProto<AuthenticatorAttestationResponse>(attestationProto, {
    clientDataJSON: { value: clientDataBuffer, enumerable: true, configurable: true },
    attestationObject: { value: attestationBuffer, enumerable: true, configurable: true },
    getTransports: {
      value: () => [...transports],
      enumerable: true,
      configurable: true,
    },
    getAuthenticatorData: {
      value: () => authDataBuffer.slice(0),
      enumerable: true,
      configurable: true,
    },
    getPublicKey: {
      value: () => (publicKeyBuffer ? publicKeyBuffer.slice(0) : null),
      enumerable: true,
      configurable: true,
    },
    getPublicKeyAlgorithm: {
      value: () => result.algorithm,
      enumerable: true,
      configurable: true,
    },
  });

  const credProto =
    typeof PublicKeyCredential !== "undefined" ? PublicKeyCredential.prototype : undefined;

  return createWithProto<PublicKeyCredential>(credProto, {
    id: { value: result.id, enumerable: true, configurable: true },
    rawId: { value: rawIdBuffer, enumerable: true, configurable: true },
    type: { value: "public-key", enumerable: true, configurable: true },
    authenticatorAttachment: { value: "platform", enumerable: true, configurable: true },
    response: { value: response, enumerable: true, configurable: true },
    getClientExtensionResults: {
      value: () => structuredClone(extensionResults),
      enumerable: true,
      configurable: true,
    },
    toJSON: {
      value: () => ({
        id: result.id,
        rawId: result.rawId,
        type: "public-key",
        authenticatorAttachment: "platform",
        clientExtensionResults: structuredClone(extensionResults),
        response: {
          clientDataJSON: result.clientDataJson,
          attestationObject: result.attestationObject,
          transports: [...transports],
          authenticatorData: result.authenticatorData,
          publicKey: result.publicKeySpki,
          publicKeyAlgorithm: result.algorithm,
        },
      }),
      enumerable: true,
      configurable: true,
    },
  });
}

export function buildPublicKeyGetCredential(result: PasskeyAssertResult): PublicKeyCredential {
  const clientDataBuffer = base64UrlToArrayBuffer(result.clientDataJson);
  const authDataBuffer = base64UrlToArrayBuffer(result.authenticatorData);
  const signatureBuffer = base64UrlToArrayBuffer(result.signature);
  const userHandleBuffer = result.userHandle ? base64UrlToArrayBuffer(result.userHandle) : null;
  const rawIdBuffer = base64UrlToArrayBuffer(result.rawId);

  const assertionProto =
    typeof AuthenticatorAssertionResponse !== "undefined"
      ? AuthenticatorAssertionResponse.prototype
      : undefined;

  const response = createWithProto<AuthenticatorAssertionResponse>(assertionProto, {
    clientDataJSON: { value: clientDataBuffer, enumerable: true, configurable: true },
    authenticatorData: { value: authDataBuffer, enumerable: true, configurable: true },
    signature: { value: signatureBuffer, enumerable: true, configurable: true },
    userHandle: { value: userHandleBuffer, enumerable: true, configurable: true },
  });

  const credProto =
    typeof PublicKeyCredential !== "undefined" ? PublicKeyCredential.prototype : undefined;

  return createWithProto<PublicKeyCredential>(credProto, {
    id: { value: result.id, enumerable: true, configurable: true },
    rawId: { value: rawIdBuffer, enumerable: true, configurable: true },
    type: { value: "public-key", enumerable: true, configurable: true },
    authenticatorAttachment: { value: "platform", enumerable: true, configurable: true },
    response: { value: response, enumerable: true, configurable: true },
    getClientExtensionResults: {
      value: () => ({}),
      enumerable: true,
      configurable: true,
    },
    toJSON: {
      value: () => ({
        id: result.id,
        rawId: result.rawId,
        type: "public-key",
        authenticatorAttachment: "platform",
        clientExtensionResults: {},
        response: {
          clientDataJSON: result.clientDataJson,
          authenticatorData: result.authenticatorData,
          signature: result.signature,
          userHandle: result.userHandle,
        },
      }),
      enumerable: true,
      configurable: true,
    },
  });
}
