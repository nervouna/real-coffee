import {
  WEBAUTHN_BRIDGE_CHANNEL,
  buildPublicKeyCreateCredential,
  buildPublicKeyGetCredential,
  createWebAuthnDomException,
  serializeCreateOptions,
  serializeGetOptions,
  type SerializedPasskeyCreateOptions,
  type SerializedPasskeyGetOptions,
  type WebAuthnIsolatedToMainMessage,
  type WebAuthnMainToIsolatedMessage,
} from "../shared/webauthn.ts";

export interface WebAuthnInterceptorOptions {
  win?: Window;
  nav?: Navigator;
  ackTimeoutMs?: number;
}

export interface WebAuthnInterceptorHandle {
  uninstall: () => void;
}

type CredentialsCreateFn = (options?: CredentialCreationOptions) => Promise<Credential | null>;
type CredentialsGetFn = (options?: CredentialRequestOptions) => Promise<Credential | null>;

type BridgeOutcome =
  | { kind: "fallback" }
  | { kind: "aborted" }
  | { kind: "error"; errorName: string; message: string }
  | { kind: "message"; msg: Extract<WebAuthnIsolatedToMainMessage, { kind: "response"; outcome: "fulfilled" }> };

const INSTALLED_MARKER = Symbol.for("real-coffee.webauthn.installed");

function resolvePostMessageTargetOrigin(win: Window): string {
  const origin = win.location?.origin;
  if (typeof origin === "string" && origin.length > 0 && origin !== "null") {
    return origin;
  }
  return "*";
}

function generateRequestId(counter: number): string {
  if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
    return crypto.randomUUID();
  }
  return `rc-wa-${Date.now()}-${counter}-${Math.random().toString(36).slice(2, 10)}`;
}

function isIsolatedToMainMessage(
  data: unknown,
  requestId: string,
): data is WebAuthnIsolatedToMainMessage {
  if (!data || typeof data !== "object") {
    return false;
  }
  const msg = data as Record<string, unknown>;
  return (
    msg.channel === WEBAUTHN_BRIDGE_CHANNEL &&
    msg.direction === "to-main" &&
    msg.requestId === requestId &&
    (msg.kind === "ack" || msg.kind === "response")
  );
}

function restoreMethod(
  target: object,
  key: "create" | "get",
  originalDescriptor: PropertyDescriptor | undefined,
): void {
  if (originalDescriptor) {
    Object.defineProperty(target, key, originalDescriptor);
  } else {
    delete (target as Record<string, unknown>)[key];
  }
}

export function installWebAuthnInterceptor(
  options: WebAuthnInterceptorOptions = {},
): WebAuthnInterceptorHandle {
  const win = options.win ?? (typeof window !== "undefined" ? window : undefined);
  const nav = options.nav ?? (typeof navigator !== "undefined" ? navigator : undefined);
  const ackTimeoutMs = options.ackTimeoutMs ?? 250;

  if (!win || !nav || !nav.credentials) {
    return { uninstall: () => {} };
  }

  const credentials = nav.credentials as unknown as Record<PropertyKey, unknown> &
    CredentialsContainer;
  if (credentials[INSTALLED_MARKER]) {
    return { uninstall: () => {} };
  }

  const origCreateDescriptor = Object.getOwnPropertyDescriptor(credentials, "create");
  const origGetDescriptor = Object.getOwnPropertyDescriptor(credentials, "get");
  const originalCreate: CredentialsCreateFn = credentials.create.bind(credentials);
  const originalGet: CredentialsGetFn = credentials.get.bind(credentials);

  let uninstalled = false;
  let requestCounter = 0;

  const sendCeremonyRequest = (
    requestPayload:
      | { kind: "create"; options: SerializedPasskeyCreateOptions }
      | { kind: "get"; options: SerializedPasskeyGetOptions },
    signal: AbortSignal | undefined,
  ): Promise<BridgeOutcome> => {
    if (uninstalled) {
      return Promise.resolve({ kind: "fallback" });
    }
    if (signal?.aborted) {
      return Promise.resolve({ kind: "aborted" });
    }

    const requestId = generateRequestId(++requestCounter);
    const targetOrigin = resolvePostMessageTargetOrigin(win);

    return new Promise<BridgeOutcome>((resolve) => {
      let settled = false;
      let ackTimer: ReturnType<typeof setTimeout> | null = null;

      const cleanup = (): void => {
        if (ackTimer !== null) {
          clearTimeout(ackTimer);
          ackTimer = null;
        }
        win.removeEventListener("message", onMessage as EventListener);
        if (signal && onAbort) {
          signal.removeEventListener("abort", onAbort);
        }
      };

      const finish = (outcome: BridgeOutcome): void => {
        if (settled) {
          return;
        }
        settled = true;
        cleanup();
        resolve(outcome);
      };

      const onAbort = (): void => {
        const abortMessage: WebAuthnMainToIsolatedMessage = {
          channel: WEBAUTHN_BRIDGE_CHANNEL,
          direction: "to-isolated",
          requestId,
          kind: "abort",
        };
        try {
          win.postMessage(abortMessage, targetOrigin);
        } catch {
        }
        finish({ kind: "aborted" });
      };

      const onMessage = (event: MessageEvent): void => {
        if (event.source !== win) {
          return;
        }
        if (!isIsolatedToMainMessage(event.data, requestId)) {
          return;
        }
        const msg = event.data;
        if (msg.kind === "ack") {
          if (ackTimer !== null) {
            clearTimeout(ackTimer);
            ackTimer = null;
          }
          return;
        }
        if (msg.outcome === "fallback") {
          finish({ kind: "fallback" });
          return;
        }
        if (msg.outcome === "error") {
          finish({
            kind: "error",
            errorName: msg.errorName,
            message: msg.message,
          });
          return;
        }
        finish({ kind: "message", msg });
      };

      win.addEventListener("message", onMessage as EventListener);
      if (signal) {
        signal.addEventListener("abort", onAbort, { once: true });
      }

      ackTimer = setTimeout(() => {
        finish({ kind: "fallback" });
      }, ackTimeoutMs);
      if (typeof ackTimer === "object" && ackTimer !== null && "unref" in ackTimer) {
        (ackTimer as { unref?: () => void }).unref?.();
      }

      const outgoing: WebAuthnMainToIsolatedMessage =
        requestPayload.kind === "create"
          ? {
              channel: WEBAUTHN_BRIDGE_CHANNEL,
              direction: "to-isolated",
              requestId,
              kind: "create",
              options: requestPayload.options,
            }
          : {
              channel: WEBAUTHN_BRIDGE_CHANNEL,
              direction: "to-isolated",
              requestId,
              kind: "get",
              options: requestPayload.options,
            };

      try {
        win.postMessage(outgoing, targetOrigin);
      } catch {
        finish({ kind: "fallback" });
      }
    });
  };

  const interceptedCreate: CredentialsCreateFn = async (createOptions) => {
    if (uninstalled || !createOptions || !createOptions.publicKey) {
      return originalCreate(createOptions);
    }
    if (createOptions.signal?.aborted) {
      throw createWebAuthnDomException("AbortError", "The operation was aborted.");
    }

    let serialized: SerializedPasskeyCreateOptions;
    try {
      const defaultRpId = (win.location?.hostname ?? "").trim();
      serialized = serializeCreateOptions(createOptions.publicKey, defaultRpId);
    } catch {
      return originalCreate(createOptions);
    }

    if (!serialized.rpId || !serialized.challenge) {
      return originalCreate(createOptions);
    }

    const outcome = await sendCeremonyRequest(
      { kind: "create", options: serialized },
      createOptions.signal,
    );

    if (outcome.kind === "aborted") {
      throw createWebAuthnDomException("AbortError", "The operation was aborted.");
    }
    if (outcome.kind === "error") {
      throw createWebAuthnDomException(outcome.errorName, outcome.message);
    }
    if (outcome.kind === "message" && outcome.msg.operation === "create") {
      return buildPublicKeyCreateCredential(
        outcome.msg.result,
        outcome.msg.discoverable,
        outcome.msg.credPropsRequested,
      );
    }
    return originalCreate(createOptions);
  };

  const interceptedGet: CredentialsGetFn = async (requestOptions) => {
    if (
      uninstalled ||
      !requestOptions ||
      !requestOptions.publicKey ||
      requestOptions.mediation === "conditional"
    ) {
      return originalGet(requestOptions);
    }
    if (requestOptions.signal?.aborted) {
      throw createWebAuthnDomException("AbortError", "The operation was aborted.");
    }

    let serialized: SerializedPasskeyGetOptions;
    try {
      const defaultRpId = (win.location?.hostname ?? "").trim();
      serialized = serializeGetOptions(requestOptions.publicKey, defaultRpId);
    } catch {
      return originalGet(requestOptions);
    }

    if (!serialized.rpId || !serialized.challenge) {
      return originalGet(requestOptions);
    }

    const outcome = await sendCeremonyRequest(
      { kind: "get", options: serialized },
      requestOptions.signal,
    );

    if (outcome.kind === "aborted") {
      throw createWebAuthnDomException("AbortError", "The operation was aborted.");
    }
    if (outcome.kind === "error") {
      throw createWebAuthnDomException(outcome.errorName, outcome.message);
    }
    if (outcome.kind === "message" && outcome.msg.operation === "get") {
      return buildPublicKeyGetCredential(outcome.msg.result);
    }
    return originalGet(requestOptions);
  };

  try {
    Object.defineProperty(credentials, "create", {
      value: interceptedCreate,
      configurable: true,
      writable: true,
    });
    Object.defineProperty(credentials, "get", {
      value: interceptedGet,
      configurable: true,
      writable: true,
    });
    credentials[INSTALLED_MARKER] = true;
  } catch {
    restoreMethod(credentials, "create", origCreateDescriptor);
    restoreMethod(credentials, "get", origGetDescriptor);
    return { uninstall: () => {} };
  }

  return {
    uninstall: () => {
      if (uninstalled) {
        return;
      }
      uninstalled = true;
      delete credentials[INSTALLED_MARKER];
      try {
        restoreMethod(credentials, "create", origCreateDescriptor);
        restoreMethod(credentials, "get", origGetDescriptor);
      } catch {
      }
    },
  };
}

if (typeof window !== "undefined" && typeof navigator !== "undefined" && navigator.credentials) {
  installWebAuthnInterceptor();
}
