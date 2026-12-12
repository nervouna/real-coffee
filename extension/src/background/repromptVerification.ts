import { safeErrorMessage } from "../shared/redact.ts";
import { VaultError } from "../shared/types.ts";

export const REPROMPT_PAGE_PATH = "reprompt.html";
export const CEREMONY_ID_PARAM = "ceremony";

export function repromptPageUrl(baseUrl: string, ceremonyId: string): string {
  const url = new URL(REPROMPT_PAGE_PATH, baseUrl);
  url.searchParams.set(CEREMONY_ID_PARAM, ceremonyId);
  return url.href;
}

export interface RepromptWindowOpener {
  open(ceremonyId: string): Promise<number>;
  close(windowId: number): Promise<void>;
}

export interface RepromptCeremonyTarget {
  tabId: number;
  frameId: number;
  itemId: string;
  origin: string;
  itemName: string;
}

export interface RepromptCeremonyDescription {
  origin: string;
  itemName: string;
}

export type RepromptVerifier = (masterPassword: string) => Promise<void>;

export interface RepromptVerificationGateOptions {
  opener: RepromptWindowOpener;
  verify: RepromptVerifier;
}

interface Ceremony extends RepromptCeremonyTarget {
  windowId: number | null;
  verify: RepromptVerifier;
  resolve: (masterPassword: string) => void;
  reject: (error: VaultError) => void;
}

function cancelled(): VaultError {
  return new VaultError("repromptRequired", "The master password check was cancelled");
}

function notPending(): VaultError {
  return new VaultError("forbidden", "No master password check is pending for this ceremony");
}

function redacted(error: unknown, masterPassword: string): VaultError {
  if (error instanceof VaultError) {
    return new VaultError(error.code, error.message, [masterPassword]);
  }
  return new VaultError("internalError", safeErrorMessage(error, [masterPassword]), [masterPassword]);
}

export class RepromptVerificationGate {
  private readonly opener: RepromptWindowOpener;
  private readonly verify: RepromptVerifier;
  private readonly ceremonies = new Map<string, Ceremony>();

  constructor(options: RepromptVerificationGateOptions) {
    this.opener = options.opener;
    this.verify = options.verify;
  }

  request(target: RepromptCeremonyTarget, verify?: RepromptVerifier): Promise<string> {
    this.cancelWhere((ceremony) => ceremony.tabId === target.tabId && ceremony.frameId === target.frameId);
    const ceremonyId = crypto.randomUUID();
    return new Promise<string>((resolve, reject) => {
      const ceremony: Ceremony = {
        tabId: target.tabId,
        frameId: target.frameId,
        itemId: target.itemId,
        origin: target.origin,
        itemName: target.itemName,
        windowId: null,
        verify: verify ?? this.verify,
        resolve,
        reject,
      };
      this.ceremonies.set(ceremonyId, ceremony);
      let opening: Promise<number>;
      try {
        opening = Promise.resolve(this.opener.open(ceremonyId));
      } catch (error) {
        opening = Promise.reject(error);
      }
      opening.then(
        (windowId) => {
          if (this.ceremonies.get(ceremonyId) === ceremony) {
            ceremony.windowId = windowId;
          } else {
            this.closeWindow(windowId);
          }
        },
        () => {
          if (this.ceremonies.get(ceremonyId) === ceremony) {
            this.ceremonies.delete(ceremonyId);
            ceremony.reject(cancelled());
          }
        },
      );
    });
  }

  describe(ceremonyId: string): RepromptCeremonyDescription {
    const ceremony = this.ceremonies.get(ceremonyId);
    if (!ceremony) {
      throw notPending();
    }
    return { origin: ceremony.origin, itemName: ceremony.itemName };
  }

  async submit(ceremonyId: string, masterPassword: string): Promise<{ verified: true }> {
    const ceremony = this.ceremonies.get(ceremonyId);
    if (!ceremony) {
      throw notPending();
    }
    try {
      await ceremony.verify(masterPassword);
    } catch (error) {
      throw redacted(error, masterPassword);
    }
    if (this.ceremonies.get(ceremonyId) !== ceremony) {
      throw notPending();
    }
    this.ceremonies.delete(ceremonyId);
    if (ceremony.windowId !== null) {
      this.closeWindow(ceremony.windowId);
    }
    ceremony.resolve(masterPassword);
    return { verified: true };
  }

  windowClosed(windowId: number): void {
    this.cancelWhere((ceremony) => ceremony.windowId === windowId);
  }

  frameNavigated(tabId: number, frameId: number): void {
    this.cancelWhere((ceremony) => ceremony.tabId === tabId && (frameId === 0 || ceremony.frameId === frameId));
  }

  tabRemoved(tabId: number): void {
    this.cancelWhere((ceremony) => ceremony.tabId === tabId);
  }

  locked(): void {
    this.cancelWhere(() => true);
  }

  private cancelWhere(matches: (ceremony: Ceremony) => boolean): void {
    for (const [ceremonyId, ceremony] of [...this.ceremonies]) {
      if (!matches(ceremony)) {
        continue;
      }
      this.ceremonies.delete(ceremonyId);
      if (ceremony.windowId !== null) {
        this.closeWindow(ceremony.windowId);
      }
      ceremony.reject(cancelled());
    }
  }

  private closeWindow(windowId: number): void {
    void Promise.resolve()
      .then(() => this.opener.close(windowId))
      .catch(() => {});
  }
}
