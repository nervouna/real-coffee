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
  userVerified: boolean;
  excludeCredentialIds: string[];
  credPropsRequested: boolean;
}

export interface SerializedPasskeyGetOptions {
  rpId: string;
  challenge: string;
  allowCredentialIds: string[];
  userVerified: boolean;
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
  const userVerified = sel?.userVerification !== "discouraged";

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
    userVerified,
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
  const userVerified = publicKey.userVerification !== "discouraged";

  return {
    rpId,
    challenge,
    allowCredentialIds,
    userVerified,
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
