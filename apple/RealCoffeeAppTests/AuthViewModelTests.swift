import Foundation
import RealCoffeeKit
import Security
import Testing
@testable import RealCoffee

@Suite
struct AuthViewModelTests {
    @Test
    @MainActor
    func signInWithTwoFactorChallengeAndRememberDevice() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true

        let auth = AuthViewModel()
        auth.serverUrl = "https://vault.selfhosted.example"
        auth.email = "alice@example.com"
        auth.masterPassword = "MasterPassword!2026"

        await auth.signIn(store: harness.store)

        #expect(auth.isTwoFactorSheetPresented)
        #expect(auth.twoFactorChallenge?.providers == [.authenticator, .email])
        #expect(auth.selectedTwoFactorProvider == .authenticator)
        #expect(harness.store.status == .signedOut)

        auth.twoFactorCode = "123456"
        auth.rememberDevice = true
        await auth.submitTwoFactor(store: harness.store)

        #expect(!auth.isTwoFactorSheetPresented)
        #expect(auth.twoFactorChallenge == nil)
        #expect(auth.masterPassword.isEmpty)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(harness.store.status == .unlocked)
        #expect(harness.store.baseUrl == "https://vault.selfhosted.example")
        #expect(harness.engine.lastRememberFlag == true)
        #expect(harness.engine.syncCallCount == 1)
    }

    @Test
    @MainActor
    func autoBiometricUnlockTriggersOnLockedAppearanceAndFallsBackToPassword() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "1", name: "GitHub"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let auth = AuthViewModel()
        harness.biometrics.nextResult = .failure(.cancelled)

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(auth.hasAttemptedAutoBiometricUnlock)
        #expect(harness.store.status == .locked)

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(auth.biometricUnlockAttemptCount == 1)

        harness.biometrics.nextResult = .success(())
        await auth.unlockWithBiometrics(store: harness.store)
        #expect(auth.biometricUnlockAttemptCount == 2)
        #expect(harness.store.status == .unlocked)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)

        try await harness.store.lock()
        auth.resetLockPresentationState()
        harness.biometrics.nextResult = .failure(.unavailable("No Touch ID"))

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(harness.store.status == .locked)

        auth.unlockPassword = "MasterPassword!2026"
        await auth.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .unlocked)
        #expect(auth.unlockPassword.isEmpty)
    }

    @Test
    @MainActor
    func autoBiometricUnlockSkippedWhenDisabledInSettings() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        harness.store.isBiometricUnlockEnabled = false

        let auth = AuthViewModel()
        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)

        #expect(auth.biometricUnlockAttemptCount == 0)
        #expect(harness.biometrics.callCount == 0)
        #expect(harness.store.status == .locked)
    }

    @Test
    @MainActor
    func keychainErrorsDescribeThemselvesWithTheNumericStatus() {
        #expect(
            AuthViewModel.describeError(KeychainStoreError.osStatus(errSecInteractionNotAllowed))
                == "The keychain could not complete the request (status -25308)."
        )
        #expect(
            AuthViewModel.describeError(KeychainStoreError.osStatus(errSecIO))
                == "The keychain could not complete the request (status -36)."
        )
        #expect(
            AuthViewModel.describeError(KeychainStoreError.unexpectedResult)
                == "The keychain returned an unexpected result."
        )
        #expect(
            AuthViewModel.describeError(KeychainStoreError.invalidData)
                == "The keychain item is missing or invalid."
        )
        #expect(
            AuthViewModel.describeError(KeychainStoreError.encodingFailed)
                == "The keychain item could not be encoded."
        )
        #expect(
            AuthViewModel.describeError(KeychainStoreError.decodingFailed)
                == "The keychain item could not be decoded."
        )
    }
}
