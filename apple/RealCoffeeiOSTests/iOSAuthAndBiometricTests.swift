import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSAuthAndBiometricTests {
    @Test
    @MainActor
    func signInWithTwoFactorChallengeAndRememberDevice() async throws {
        let harness = iOSTestStoreHarness.make()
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
    func rememberedServerAndEmailPersistAcrossSignOutWithoutPassword() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let auth = AuthViewModel()
        auth.serverUrl = "https://vw.internal.example"
        auth.email = "alice@internal.example"
        auth.masterPassword = "MasterPassword!2026"

        await auth.signIn(store: harness.store)
        auth.saveRememberedAccount(to: harness.userDefaults)
        #expect(harness.store.status == .unlocked)

        try await harness.store.signOut()

        let relaunchedAuth = AuthViewModel()
        relaunchedAuth.loadRememberedAccount(from: harness.userDefaults)
        #expect(relaunchedAuth.serverUrl == "https://vw.internal.example")
        #expect(relaunchedAuth.email == "alice@internal.example")
        #expect(relaunchedAuth.masterPassword.isEmpty)
    }

    @Test
    @MainActor
    func autoFaceIdTriggersOncePerLockPresentationAndFallsBackToMasterPassword() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [iOSTestFixtures.login(id: "1", name: "GitHub")]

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
        harness.biometrics.nextResult = .failure(.unavailable("No Face ID"))

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(harness.store.status == .locked)

        auth.unlockPassword = "MasterPassword!2026"
        await auth.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .unlocked)
        #expect(auth.unlockPassword.isEmpty)

        #expect(AuthViewModel.describeError(BiometricAuthError.cancelled) == "Face ID cancelled.")
    }
}
