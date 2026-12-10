import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import test from "node:test";
import { PopupController } from "../src/popup/controller.ts";
import { createMockPopupEnv } from "./popup/mockEnv.ts";
import { resolveExtensionRoot } from "./testHelpers.ts";

test("generator generates passwords and EFF passphrases and copies without clear delay issues", async () => {
  const mock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "wasm",
      nativeAvailable: false,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  await controller.generatePassword();
  assert.equal(controller.getState().generatedValue, "Generated-Password-99!");

  controller.setGeneratorMode("passphrase");
  await controller.generatePassphrase();
  assert.equal(
    controller.getState().generatedValue,
    "correct-horse-battery-staple-coffee-9",
  );

  await controller.copyGeneratedValue();
  const copied = mock.calls.runtimeRequests.find(
    (r) =>
      r.type === "clipboard:copy" &&
      r.text === "correct-horse-battery-staple-coffee-9",
  );
  assert.ok(copied);
});

test("Watchtower loads report, jumps to item, and handles Native mode unsupported gracefully", async () => {
  const wasmMock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "wasm",
      nativeAvailable: false,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: false,
      lastSyncAt: null,
      version: null,
    },
    items: [
      {
        id: "weak-1",
        organizationId: null,
        folderId: null,
        cipherType: "login",
        name: "Old Forum",
        notes: null,
        favorite: false,
        reprompt: null,
        fields: [],
        login: {
          username: "alice",
          password: "password123",
          totp: null,
          uris: [],
        },
        secureNote: null,
        card: null,
        identity: null,
        revisionDate: null,
        creationDate: null,
        deletedDate: null,
      },
    ],
    watchtowerReport: {
      totalLogins: 1,
      weakPasswords: [
        {
          itemId: "weak-1",
          itemName: "Old Forum",
          username: "alice",
          assessment: {
            strength: "veryWeak",
            score: 0,
            reasons: ["commonPassword", "tooShort"],
            isWeak: true,
          },
        },
      ],
      reusedPasswordGroups: [],
      missingTwoFactor: [{ itemId: "weak-1", itemName: "Old Forum", username: "alice" }],
      reusedItemCount: 0,
      expiringCredentials: [],
    },
  });

  const controller = new PopupController(wasmMock.env);
  await controller.initialize();
  await controller.setActiveViewTab("watchtower");

  assert.equal(controller.getState().watchtowerUnsupported, false);
  assert.equal(controller.getState().watchtowerReport?.weakPasswords.length, 1);

  await controller.jumpToWatchtowerItem("weak-1");
  assert.equal(controller.getState().activeViewTab, "vault");
  assert.equal(controller.getState().selectedItem?.id, "weak-1");

  const nativeMock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "native",
      nativeAvailable: true,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: true,
      lastSyncAt: null,
      version: "0.1.0",
    },
    watchtowerUnsupported: true,
  });

  const nativeController = new PopupController(nativeMock.env);
  await nativeController.initialize();
  await nativeController.setActiveViewTab("watchtower");

  assert.equal(nativeController.getState().watchtowerUnsupported, true);
  assert.equal(nativeController.getState().notice, null);
});

test("settings updates transport preference, timeouts, autoCopyTotp, and copies chrome.runtime.id", async () => {
  const mock = createMockPopupEnv({
    status: {
      status: "unlocked",
      transport: "native",
      nativeAvailable: true,
      email: "alice@example.com",
      baseUrl: "https://vault.example",
      canUnlockWithBiometrics: true,
      lastSyncAt: null,
      version: "0.1.0",
    },
    extensionId: "ext-id-real-coffee-123",
  });

  const controller = new PopupController(mock.env);
  await controller.initialize();

  assert.equal(controller.getState().extensionId, "ext-id-real-coffee-123");

  await controller.copyExtensionId();
  const extCopy = mock.calls.runtimeRequests.find(
    (r) => r.type === "clipboard:copy" && r.text === "ext-id-real-coffee-123",
  );
  assert.ok(extCopy);

  await controller.setAutoCopyTotp(true);
  assert.equal(controller.getState().preferences.autoCopyTotp, true);
  assert.deepEqual(mock.calls.savedPreferences.at(-1), { autoCopyTotp: true });

  await controller.updateSettings({
    transportPreference: "wasm",
    clipboardClearSeconds: 45,
    lockTimeoutMinutes: 10,
  });
  assert.equal(controller.getState().settings.transportPreference, "wasm");
  assert.equal(controller.getState().settings.clipboardClearSeconds, 45);
  assert.equal(controller.getState().settings.lockTimeoutMinutes, 10);
});

test("popup build artifacts in dist/ exist without inline scripts, inline styles, or HTML comments", () => {
  const distDir = path.join(resolveExtensionRoot(), "dist");
  const html = fs.readFileSync(path.join(distDir, "popup.html"), "utf8");
  const css = fs.readFileSync(path.join(distDir, "popup.css"), "utf8");
  const js = fs.readFileSync(path.join(distDir, "popup.js"), "utf8");

  assert.ok(html.length > 0);
  assert.ok(css.length > 0);
  assert.ok(js.length > 0);
  assert.equal(html.includes("<!--"), false);
  assert.equal(/<style\b/i.test(html), false);
  assert.equal(/<script(?![^>]*\bsrc=)/i.test(html), false);
});
