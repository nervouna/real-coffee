import {
  requiresReprompt,
  type ActiveVaultTransport,
  type PasskeySummary,
  type UserVerificationPreference,
  type VaultErrorCode,
} from "../shared/types.ts";
import {
  WEBAUTHN_BRIDGE_CHANNEL,
  normalizeRpId,
  validatedRpIdForOrigin,
  type SerializedPasskeyCreateOptions,
  type SerializedPasskeyGetOptions,
  type WebAuthnIsolatedToMainMessage,
  type WebAuthnMainToIsolatedMessage,
} from "../shared/webauthn.ts";
import type { RuntimeSender } from "./filler.ts";
import type { PasskeyPrompt } from "./passkeyPrompt.ts";
import type { ShadowToast } from "./shadowUi.ts";

export interface WebAuthnBridgeOptions {
  win: Window;
  doc: Document;
  prompt: PasskeyPrompt;
  sendRuntimeMessage: RuntimeSender;
  toast?: ShadowToast;
}

const SUPPORTED_COSE_ALGORITHMS = new Set<number>([-7, -8]);

type CeremonyAccess = "fallback" | "aborted" | { verified: boolean; transport: ActiveVaultTransport };

type CeremonyVerification =
  | { userVerification: UserVerificationPreference }
  | { userVerified: boolean };

function ceremonyVerification(
  access: { verified: boolean; transport: ActiveVaultTransport },
  requirement: UserVerificationPreference,
): CeremonyVerification | null {
  if (access.transport === "native") {
    return { userVerification: requirement };
  }
  if (requirement === "required" && !access.verified) {
    return null;
  }
  return { userVerified: access.verified };
}

function isMainToIsolatedMessage(data: unknown): data is WebAuthnMainToIsolatedMessage {
  if (!data || typeof data !== "object") {
    return false;
  }
  const msg = data as Record<string, unknown>;
  return (
    msg.channel === WEBAUTHN_BRIDGE_CHANNEL &&
    msg.direction === "to-isolated" &&
    typeof msg.requestId === "string" &&
    msg.requestId.length > 0 &&
    (msg.kind === "create" || msg.kind === "get" || msg.kind === "abort")
  );
}

function resolvePostMessageTargetOrigin(win: Window): string {
  const origin = win.location?.origin;
  if (typeof origin === "string" && origin.length > 0 && origin !== "null") {
    return origin;
  }
  return "*";
}

function isSupportedAlgList(algs: readonly number[]): boolean {
  if (algs.length === 0) {
    return true;
  }
  return algs.some((alg) => SUPPORTED_COSE_ALGORITHMS.has(alg));
}

function isBiometricRetryCode(code: VaultErrorCode): boolean {
  return (
    code === "locked" ||
    code === "authFailed" ||
    code === "biometricsCancelled" ||
    code === "biometricsUnavailable"
  );
}

export class WebAuthnBridge {
  private readonly win: Window;
  private readonly doc: Document;
  private readonly prompt: PasskeyPrompt;
  private readonly sendRuntimeMessage: RuntimeSender;
  private readonly toast: ShadowToast | undefined;

  private attached = false;
  private destroyed = false;
  private ceremonyQueue: Promise<void> = Promise.resolve();
  private readonly requestAborters = new Map<string, AbortController>();
  private readonly abortedRequests = new Set<string>();

  private readonly onMessageBound: (event: MessageEvent) => void;

  constructor(options: WebAuthnBridgeOptions) {
    this.win = options.win;
    this.doc = options.doc;
    this.prompt = options.prompt;
    this.sendRuntimeMessage = options.sendRuntimeMessage;
    this.toast = options.toast;

    this.onMessageBound = (event: MessageEvent) => {
      this.handleWindowMessage(event);
    };
  }

  attach(): void {
    if (this.attached || this.destroyed) {
      return;
    }
    this.attached = true;
    this.win.addEventListener("message", this.onMessageBound as EventListener);
  }

  destroy(): void {
    if (this.destroyed) {
      return;
    }
    this.destroyed = true;
    if (this.attached) {
      this.win.removeEventListener("message", this.onMessageBound as EventListener);
      this.attached = false;
    }
    for (const controller of this.requestAborters.values()) {
      controller.abort();
    }
    this.requestAborters.clear();
    this.abortedRequests.clear();
    this.prompt.cancel();
  }

  private postToMain(message: WebAuthnIsolatedToMainMessage): void {
    if (this.destroyed) {
      return;
    }
    try {
      this.win.postMessage(message, resolvePostMessageTargetOrigin(this.win));
    } catch {
    }
  }

  private handleWindowMessage(event: MessageEvent): void {
    if (this.destroyed || event.source !== this.win) {
      return;
    }
    if (!isMainToIsolatedMessage(event.data)) {
      return;
    }

    const msg = event.data;
    if (msg.kind === "abort") {
      this.abortedRequests.add(msg.requestId);
      const controller = this.requestAborters.get(msg.requestId);
      if (controller) {
        controller.abort();
      }
      this.prompt.cancel();
      return;
    }

    this.postToMain({
      channel: WEBAUTHN_BRIDGE_CHANNEL,
      direction: "to-main",
      requestId: msg.requestId,
      kind: "ack",
    });

    const controller = new AbortController();
    this.requestAborters.set(msg.requestId, controller);

    this.ceremonyQueue = this.ceremonyQueue
      .then(() => this.runQueuedCeremony(msg, controller.signal))
      .catch(() => {
        if (!controller.signal.aborted && !this.abortedRequests.has(msg.requestId)) {
          this.postToMain(this.fallbackResponse(msg.requestId));
        }
      })
      .finally(() => {
        this.requestAborters.delete(msg.requestId);
        this.abortedRequests.delete(msg.requestId);
      });
  }

  private async runQueuedCeremony(
    msg: Extract<WebAuthnMainToIsolatedMessage, { kind: "create" | "get" }>,
    signal: AbortSignal,
  ): Promise<void> {
    if (this.destroyed || signal.aborted || this.abortedRequests.has(msg.requestId)) {
      return;
    }

    const response =
      msg.kind === "create"
        ? await this.processCreate(msg.requestId, msg.options, signal)
        : await this.processGet(msg.requestId, msg.options, signal);

    if (this.destroyed || signal.aborted || this.abortedRequests.has(msg.requestId)) {
      return;
    }
    if (response) {
      this.postToMain(response);
    }
  }

  private resolveValidatedRpId(requested: string): string | null {
    const ctx = this.getTrustedOriginContext();
    if (!ctx || ctx.crossOrigin) {
      return null;
    }
    const candidate = (requested || this.doc.location?.hostname || "").trim();
    return validatedRpIdForOrigin(candidate, ctx.origin);
  }

  private getTrustedOriginContext(): { origin: string; crossOrigin: boolean } | null {
    const origin = this.doc.location?.origin ?? this.win.location?.origin ?? "";
    if (!origin || origin === "null") {
      return null;
    }
    let crossOrigin = false;
    if (this.win.top && this.win.top !== this.win.self) {
      const ancestors = (this.doc.location as Location & { ancestorOrigins?: DOMStringList })
        ?.ancestorOrigins;
      if (ancestors && typeof ancestors.length === "number") {
        for (let i = 0; i < ancestors.length; i += 1) {
          if (ancestors[i] !== origin) {
            crossOrigin = true;
            break;
          }
        }
      } else {
        try {
          crossOrigin = this.win.top.location?.origin !== origin;
        } catch {
          crossOrigin = true;
        }
      }
    }
    return { origin, crossOrigin };
  }

  private withAbortCancellation<T>(signal: AbortSignal, run: () => Promise<T>): Promise<T> {
    const onAbort = (): void => {
      this.prompt.cancel();
    };
    signal.addEventListener("abort", onAbort, { once: true });
    return run().finally(() => {
      signal.removeEventListener("abort", onAbort);
    });
  }

  private async ensureUnlockedForCeremony(
    mode: "create" | "get",
    rpId: string,
    signal: AbortSignal,
  ): Promise<CeremonyAccess> {
    let lockErrorMessage: string | null = null;
    let sawLocked = false;

    while (!this.destroyed && !signal.aborted) {
      const statusRes = await this.sendRuntimeMessage({ type: "vault:getStatus" });
      if (signal.aborted || this.destroyed) {
        return "aborted";
      }
      if (!statusRes.ok) {
        return "fallback";
      }

      const status = statusRes.result;
      if (status.status === "signedOut") {
        return "fallback";
      }
      if (status.status === "unlocked") {
        return { verified: sawLocked, transport: status.transport };
      }
      sawLocked = true;

      if (status.transport === "native" && status.canUnlockWithBiometrics) {
        const decision = await this.withAbortCancellation(signal, () =>
          this.prompt.openLockedBiometrics({
            mode,
            rpId,
            message: lockErrorMessage,
          }),
        );
        if (signal.aborted || this.destroyed) {
          return "aborted";
        }
        if (decision === "fallback") {
          return "fallback";
        }

        const unlockRes = await this.sendRuntimeMessage({
          type: "vault:unlockWithBiometrics",
          reason: `Unlock Real Coffee to use a passkey for ${rpId}`,
        });
        if (signal.aborted || this.destroyed) {
          return "aborted";
        }
        if (unlockRes.ok) {
          if (unlockRes.result.status === "unlocked") {
            return { verified: true, transport: unlockRes.result.transport };
          }
          lockErrorMessage = null;
          continue;
        }
        if (isBiometricRetryCode(unlockRes.error.code)) {
          lockErrorMessage = unlockRes.error.message;
          continue;
        }
        return "fallback";
      }

      const wasmDecision = await this.withAbortCancellation(signal, () =>
        this.prompt.openLockedWasm({
          mode,
          rpId,
          message: lockErrorMessage,
        }),
      );
      if (signal.aborted || this.destroyed) {
        return "aborted";
      }
      if (wasmDecision === "fallback") {
        return "fallback";
      }
      lockErrorMessage = null;
    }

    return "aborted";
  }

  private async processGet(
    requestId: string,
    options: SerializedPasskeyGetOptions,
    signal: AbortSignal,
  ): Promise<WebAuthnIsolatedToMainMessage | null> {
    const rpId = this.resolveValidatedRpId(options.rpId);
    if (!rpId || !options.challenge) {
      return this.fallbackResponse(requestId);
    }
    const originCtx = this.getTrustedOriginContext();
    if (!originCtx) {
      return this.fallbackResponse(requestId);
    }

    const access = await this.ensureUnlockedForCeremony("get", rpId, signal);
    if (access === "aborted") {
      return null;
    }
    if (access === "fallback") {
      return this.fallbackResponse(requestId);
    }
    const verification = ceremonyVerification(access, options.userVerification);
    if (!verification) {
      return this.fallbackResponse(requestId);
    }

    const listRes = await this.sendRuntimeMessage({
      type: "vault:listPasskeysForRp",
      rpId,
      allowCredentialIds:
        options.allowCredentialIds.length > 0 ? options.allowCredentialIds : undefined,
    });
    if (signal.aborted || this.destroyed) {
      return null;
    }
    if (!listRes.ok) {
      return this.fallbackResponse(requestId);
    }

    const matchingPasskeys = this.filterMatchingPasskeys(listRes.result.passkeys, rpId);
    if (matchingPasskeys.length === 0) {
      return this.fallbackResponse(requestId);
    }

    const decision = await this.withAbortCancellation(signal, () =>
      this.prompt.openGetChooser({
        rpId,
        passkeys: matchingPasskeys,
      }),
    );
    if (signal.aborted || this.destroyed) {
      return null;
    }
    if (decision.action === "fallback") {
      return this.fallbackResponse(requestId);
    }

    const assertRes = await this.sendRuntimeMessage({
      type: "vault:assertPasskey",
      request: {
        itemId: decision.passkey.itemId,
        credentialId: decision.passkey.credentialId,
        rpId,
        challenge: options.challenge,
        origin: originCtx.origin,
        crossOrigin: originCtx.crossOrigin,
        ...verification,
      },
    });
    if (signal.aborted || this.destroyed) {
      return null;
    }
    if (!assertRes.ok) {
      return this.fallbackResponse(requestId);
    }

    this.toast?.show(`Signed in with passkey for ${rpId}`);
    return {
      channel: WEBAUTHN_BRIDGE_CHANNEL,
      direction: "to-main",
      requestId,
      kind: "response",
      outcome: "fulfilled",
      operation: "get",
      result: assertRes.result,
    };
  }

  private async processCreate(
    requestId: string,
    options: SerializedPasskeyCreateOptions,
    signal: AbortSignal,
  ): Promise<WebAuthnIsolatedToMainMessage | null> {
    const rpId = this.resolveValidatedRpId(options.rpId);
    if (!rpId || !options.challenge || !options.userHandle) {
      return this.fallbackResponse(requestId);
    }
    const originCtx = this.getTrustedOriginContext();
    if (!originCtx) {
      return this.fallbackResponse(requestId);
    }
    if (!isSupportedAlgList(options.pubKeyCredParams)) {
      return this.fallbackResponse(requestId);
    }

    const access = await this.ensureUnlockedForCeremony("create", rpId, signal);
    if (access === "aborted") {
      return null;
    }
    if (access === "fallback") {
      return this.fallbackResponse(requestId);
    }
    const verification = ceremonyVerification(access, options.userVerification);
    if (!verification) {
      return this.fallbackResponse(requestId);
    }

    if (options.excludeCredentialIds.length > 0) {
      const existingRes = await this.sendRuntimeMessage({
        type: "vault:listPasskeysForRp",
        rpId,
        allowCredentialIds: options.excludeCredentialIds,
      });
      if (signal.aborted || this.destroyed) {
        return null;
      }
      if (
        existingRes.ok &&
        this.filterMatchingPasskeys(existingRes.result.passkeys, rpId).length > 0
      ) {
        return {
          channel: WEBAUTHN_BRIDGE_CHANNEL,
          direction: "to-main",
          requestId,
          kind: "response",
          outcome: "error",
          errorName: "InvalidStateError",
          message: "Passkey already exists for an excluded credential.",
        };
      }
    }

    const itemsRes = await this.sendRuntimeMessage({
      type: "vault:listItemsForUri",
      uri: originCtx.origin,
    });
    if (signal.aborted || this.destroyed) {
      return null;
    }
    const existingLogins = itemsRes.ok
      ? itemsRes.result.items.filter((item) => item.cipherType === "login" && !requiresReprompt(item))
      : [];

    const decision = await this.withAbortCancellation(signal, () =>
      this.prompt.openCreateConfirmation({
        rpId,
        rpName: options.rpName,
        userName: options.userName,
        userDisplayName: options.userDisplayName,
        existingLogins,
      }),
    );
    if (signal.aborted || this.destroyed) {
      return null;
    }
    if (decision.action === "fallback") {
      return this.fallbackResponse(requestId);
    }

    const createRes = await this.sendRuntimeMessage({
      type: "vault:createPasskey",
      request: {
        rpId,
        rpName: options.rpName,
        userHandle: options.userHandle,
        userName: options.userName,
        userDisplayName: options.userDisplayName,
        challenge: options.challenge,
        origin: originCtx.origin,
        crossOrigin: originCtx.crossOrigin,
        pubKeyCredParams: options.pubKeyCredParams,
        discoverable: options.discoverable,
        ...verification,
        excludeCredentialIds: options.excludeCredentialIds,
        targetItemId: decision.targetItemId,
        itemName: decision.itemName,
      },
    });
    if (signal.aborted || this.destroyed) {
      return null;
    }
    if (!createRes.ok) {
      if (createRes.error.code === "conflict") {
        return {
          channel: WEBAUTHN_BRIDGE_CHANNEL,
          direction: "to-main",
          requestId,
          kind: "response",
          outcome: "error",
          errorName: "InvalidStateError",
          message: createRes.error.message,
        };
      }
      return this.fallbackResponse(requestId);
    }

    this.toast?.show(`Saved passkey for ${rpId}`);
    return {
      channel: WEBAUTHN_BRIDGE_CHANNEL,
      direction: "to-main",
      requestId,
      kind: "response",
      outcome: "fulfilled",
      operation: "create",
      result: createRes.result,
      discoverable: options.discoverable,
      credPropsRequested: options.credPropsRequested,
    };
  }

  private filterMatchingPasskeys(passkeys: PasskeySummary[], rpId: string): PasskeySummary[] {
    const normalizedTarget = normalizeRpId(rpId);
    return passkeys.filter(
      (entry) => !entry.rpId || normalizeRpId(entry.rpId) === normalizedTarget,
    );
  }

  private fallbackResponse(requestId: string): WebAuthnIsolatedToMainMessage {
    return {
      channel: WEBAUTHN_BRIDGE_CHANNEL,
      direction: "to-main",
      requestId,
      kind: "response",
      outcome: "fallback",
    };
  }
}
