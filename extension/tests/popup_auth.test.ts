import assert from "node:assert/strict";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { formatTransportLabel, twoFactorProviderLabel } from "../src/popup/format.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";

test("transport badge label distinguishes Desktop Bridge (Touch ID) from Standalone WASM", () => {
  assert.equal(formatTransportLabel("native"), "Desktop Bridge (Touch ID)");
  assert.equal(formatTransportLabel("wasm"), "Standalone WASM");
  assert.equal(twoFactorProviderLabel(0), "Authenticator App");
  assert.equal(twoFactorProviderLabel(1), "Email");
});

test("native locked view auto-initiates Touch ID once and supports Master Password fallback", async () => {
  let biometricAttempts = 0;
  const mock = createMockPopupEnv({
    status: {
      status: "locked",
      transport: "native",
      nativeAvailable: true,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: true,
      lastSyncAt: null,
      version: "0.1.0",
    },
    onMessage: async (req) => {
      if (req.type === "vault:unlockWithBiometrics") {
        biometricAttempts += 1;
        return {
          ok: false,
          error: { code: "biometricsCancelled", message: "Touch ID was cancelled" },
        };
      }
      return undefined;
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  assert.equal(biometricAttempts, 1);
  assert.equal(controller.getState().biometricAutoAttempted, true);
  assert.equal(controller.getState().status?.status, "locked");
  assert.equal(controller.getState().notice?.kind, "info");

  await controller.unlockWithPassword("my-master-secret");
  assert.equal(controller.getState().status?.status, "unlocked");
  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "vault:unlockWithPassword"),
    true,
  );
});

test("WASM locked view unlocks with Master Password without auto-invoking Touch ID", async () => {
  const mock = createMockPopupEnv({
    status: {
      status: "locked",
      transport: "wasm",
      nativeAvailable: false,
      email: "bob@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "vault:unlockWithBiometrics"),
    false,
  );
  assert.equal(controller.getState().status?.status, "locked");

  await controller.unlockWithPassword("wasm-master-password");
  assert.equal(controller.getState().status?.status, "unlocked");
  assert.equal(controller.getState().status?.transport, "wasm");
});

test("signed-out standalone flow handles 2FA challenge with Remember this device and lock/sync", async () => {
  let signInCount = 0;
  const mock = createMockPopupEnv({
    status: {
      status: "signedOut",
      transport: "wasm",
      nativeAvailable: false,
      email: null,
      baseUrl: null,
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    onMessage: async (req) => {
      if (req.type === "vault:signIn") {
        signInCount += 1;
        if (!req.twoFactor) {
          return {
            ok: true,
            result: {
              status: "twoFactorRequired",
              challenge: {
                providers: [0, 1],
                providerData: {},
                error: null,
                errorDescription: null,
                supportsTotp: true,
              },
            },
          };
        }
        assert.equal(req.twoFactor.provider, 0);
        assert.equal(req.twoFactor.token, "654321");
        assert.equal(req.twoFactor.remember, true);
        const unlocked = {
          status: "unlocked" as const,
          transport: "wasm" as const,
          nativeAvailable: false,
          email: req.email,
          baseUrl: req.baseUrl,
          canUnlockWithBiometrics: false,
          lastSyncAt: "2026-12-05T10:00:00Z",
          version: null,
        };
        mock.setStatus(unlocked);
        return {
          ok: true,
          result: { status: "unlocked", vaultStatus: unlocked },
        };
      }
      return undefined;
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  await controller.signIn({
    baseUrl: "https://vault.example",
    email: "alice@example.com",
    masterPassword: "super-secret-password",
  });

  assert.equal(signInCount, 1);
  assert.equal(controller.getState().authStep, "twoFactor");
  assert.equal(controller.getState().twoFactorChallenge?.supportsTotp, true);

  await controller.submitTwoFactor({
    provider: 0,
    token: "654321",
    remember: true,
  });

  assert.equal(signInCount, 2);
  assert.equal(controller.getState().authStep, "credentials");
  assert.equal(controller.getState().status?.status, "unlocked");
  assert.equal(controller.getState().status?.email, "alice@example.com");

  await controller.sync();
  assert.equal(
    mock.calls.runtimeRequests.some((r) => r.type === "vault:sync"),
    true,
  );

  await controller.lock();
  assert.equal(controller.getState().status?.status, "locked");

  await controller.signOut();
  assert.equal(controller.getState().status?.status, "signedOut");
});

test("error banners redact leaked passwords from failed auth responses", async () => {
  const canary = "CANARY_SECRET_PASS_77";
  const mock = createMockPopupEnv({
    status: {
      status: "locked",
      transport: "wasm",
      nativeAvailable: false,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    onMessage: async (req) => {
      if (req.type === "vault:unlockWithPassword") {
        return {
          ok: false,
          error: {
            code: "authFailed",
            message: `Invalid password ${canary}`,
          },
        };
      }
      return undefined;
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();
  await controller.unlockWithPassword(canary);

  const notice = controller.getState().notice;
  assert.equal(notice?.kind, "error");
  assert.equal(notice?.message.includes(canary), false);
});
