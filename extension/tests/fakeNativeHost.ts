import type { ConnectNativeFn, NativePortLike } from "../src/bridge/nativeClient.ts";
import type { VaultItem, VaultItemSummary } from "../src/shared/types.ts";

export interface NativeFrame {
  id?: unknown;
  method: string;
  params?: Record<string, unknown>;
  userActivity?: boolean;
}

export type FakeHostStatus = "signedOut" | "locked" | "unlocked";

export class FakeHostError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

export type FakeHostHandler = (frame: NativeFrame, host: FakeVaultHost) => unknown;

export interface FakeHostConfig {
  initialStatus?: "signedOut" | "locked";
  items?: VaultItem[];
  handlers?: Record<string, FakeHostHandler>;
}

const UNLOCKED_METHODS = new Set([
  "listItemsForUri",
  "searchItems",
  "getItem",
  "generateTotp",
  "createItem",
  "updateItem",
  "passkey_list",
  "passkey_create",
  "passkey_assert",
]);

export class FakeNativePort implements NativePortLike {
  readonly sent: NativeFrame[] = [];
  connected = true;
  private readonly messageListeners: Array<(message: unknown) => void> = [];
  private readonly disconnectListeners: Array<() => void> = [];
  private readonly receive: (frame: NativeFrame) => void;

  readonly onMessage = {
    addListener: (listener: (message: unknown) => void): void => {
      this.messageListeners.push(listener);
    },
  };

  readonly onDisconnect = {
    addListener: (listener: () => void): void => {
      this.disconnectListeners.push(listener);
    },
  };

  constructor(receive: (frame: NativeFrame) => void) {
    this.receive = receive;
  }

  postMessage(message: unknown): void {
    if (!this.connected) {
      throw new Error("Attempting to use a disconnected port object");
    }
    const frame = structuredClone(message) as NativeFrame;
    this.sent.push(frame);
    queueMicrotask(() => this.receive(frame));
  }

  disconnect(): void {
    this.connected = false;
  }

  deliver(message: unknown): void {
    if (!this.connected) {
      return;
    }
    const copy = structuredClone(message);
    for (const listener of this.messageListeners) {
      listener(copy);
    }
  }

  exit(): void {
    if (!this.connected) {
      return;
    }
    this.connected = false;
    for (const listener of this.disconnectListeners) {
      listener();
    }
  }
}

export function summarize(item: VaultItem): VaultItemSummary {
  return {
    id: item.id,
    name: item.name,
    cipherType: item.cipherType,
    folderId: item.folderId,
    favorite: item.favorite,
    reprompt: item.reprompt,
    username: item.login?.username ?? null,
    uris: item.login?.uris ?? [],
    hasTotp: Boolean(item.login?.totp),
    score: 100,
    domainMatched: true,
    matchedFields: ["domainContext"],
  };
}

export class FakeVaultHost {
  status: FakeHostStatus;
  holdResponses = false;
  readonly held: NativeFrame[] = [];
  readonly port: FakeNativePort;
  private readonly config: FakeHostConfig;

  constructor(config: FakeHostConfig) {
    this.config = config;
    this.status = config.initialStatus ?? "locked";
    this.port = new FakeNativePort((frame) => {
      void this.receive(frame);
    });
  }

  statusResult(): Record<string, unknown> {
    const signedIn = this.status !== "signedOut";
    return {
      status: this.status,
      email: signedIn ? "native@example.com" : null,
      baseUrl: signedIn ? "https://native.example" : null,
      canUnlockWithBiometrics: this.status === "locked",
      lastSyncAt: null,
      version: "0.1.0",
    };
  }

  respond(frame: NativeFrame, result: unknown): void {
    this.port.deliver({ id: frame.id, ok: true, result });
  }

  fail(frame: NativeFrame, code: string, message: string): void {
    this.port.deliver({ id: frame.id, ok: false, error: { code, message } });
  }

  pushLocked(): void {
    if (this.status === "unlocked") {
      this.status = "locked";
    }
    this.port.deliver({ type: "status", status: "locked" });
  }

  private async receive(frame: NativeFrame): Promise<void> {
    if (this.holdResponses) {
      this.held.push(frame);
      return;
    }
    try {
      this.respond(frame, await this.execute(frame));
    } catch (error) {
      if (error instanceof FakeHostError) {
        this.fail(frame, error.code, error.message);
        return;
      }
      throw error;
    }
  }

  private async execute(frame: NativeFrame): Promise<unknown> {
    if (UNLOCKED_METHODS.has(frame.method)) {
      if (this.status === "signedOut") {
        throw new FakeHostError("notSignedIn", "Not signed in.");
      }
      if (this.status === "locked") {
        throw new FakeHostError("locked", "Vault is locked.");
      }
    }
    const custom = this.config.handlers?.[frame.method];
    if (custom) {
      return await custom(frame, this);
    }
    const items = this.config.items ?? [];
    switch (frame.method) {
      case "ping":
      case "getStatus":
        return this.statusResult();
      case "unlockWithBiometrics":
      case "unlockWithPassword":
        if (this.status === "signedOut") {
          throw new FakeHostError("notSignedIn", "Not signed in.");
        }
        this.status = "unlocked";
        return this.statusResult();
      case "lock":
        if (this.status === "unlocked") {
          this.status = "locked";
        }
        return this.statusResult();
      case "listItemsForUri":
      case "searchItems":
        return { items: items.map(summarize) };
      case "getItem": {
        const item = items.find((entry) => entry.id === frame.params?.id);
        if (!item) {
          throw new FakeHostError("notFound", "Vault item not found.");
        }
        return structuredClone(item);
      }
      case "generateTotp":
        return { code: "123456", periodSeconds: 30, remainingSeconds: 10 };
      case "generatePassword":
        return { password: "native-generated-password" };
      default:
        throw new FakeHostError("invalidRequest", `Unknown method: ${frame.method}`);
    }
  }
}

export class FakeNativeHostFactory {
  readonly applications: string[] = [];
  readonly hosts: FakeVaultHost[] = [];
  readonly config: FakeHostConfig;
  available = true;
  readonly connect: ConnectNativeFn;

  constructor(config: FakeHostConfig = {}) {
    this.config = config;
    this.connect = (application) => {
      this.applications.push(application);
      const host = new FakeVaultHost(this.config);
      this.hosts.push(host);
      if (!this.available) {
        host.holdResponses = true;
        setTimeout(() => host.port.exit(), 0);
      }
      return host.port;
    };
  }

  get current(): FakeVaultHost {
    const host = this.hosts.at(-1);
    if (!host) {
      throw new Error("no native host has been started");
    }
    return host;
  }

  get frames(): NativeFrame[] {
    return this.hosts.flatMap((host) => host.port.sent);
  }
}

export function unavailableNativeHost(): ConnectNativeFn {
  const factory = new FakeNativeHostFactory();
  factory.available = false;
  return factory.connect;
}

export async function flushMicrotasks(rounds = 5): Promise<void> {
  for (let i = 0; i < rounds; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 0));
  }
}
