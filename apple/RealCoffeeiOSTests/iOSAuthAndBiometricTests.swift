import Foundation
import RealCoffeeKit
import Security
import Testing
import UIKit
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

    @Test
    @MainActor
    func lockPasswordSubmitIgnoresEmptyAndBusyAttemptsAndUnlocksOnce() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let password = " synthetic password "
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: password
        )
        try await harness.store.lock()

        let auth = AuthViewModel()
        let lockView = iOSLockView(
            store: harness.store,
            authViewModel: auth,
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: harness.store)
        )
        var unlockCount = 0
        harness.store.onPromptedUnlock = { unlockCount += 1 }
        auth.errorMessage = "Previous attempt"
        await lockView.performPasswordUnlock()
        #expect(harness.store.status == .locked)
        #expect(auth.errorMessage == "Previous attempt")
        #expect(!auth.isLoading)

        auth.unlockPassword = password
        auth.isLoading = true
        await lockView.performPasswordUnlock()
        #expect(harness.store.status == .locked)
        #expect(auth.isLoading)
        #expect(auth.errorMessage == "Previous attempt")
        #expect(unlockCount == 0)

        auth.isLoading = false
        let go = Task { await lockView.performPasswordUnlock() }
        let tap = Task { await lockView.performPasswordUnlock() }
        await go.value
        await tap.value
        #expect(harness.store.status == .unlocked)
        #expect(unlockCount == 1)
        #expect(auth.unlockPassword.isEmpty)
        #expect(auth.errorMessage == nil)
        #expect(!auth.isLoading)
    }

    @Test
    @MainActor
    func faceIdReadRefusedForMissingInteractionShowsNoErrorAndKeepsTheAutomaticAttempt() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        let auth = AuthViewModel()
        harness.keychainBackend.authenticationGate = {
            throw KeychainStoreError.osStatus(errSecInteractionNotAllowed)
        }

        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(auth.biometricUnlockAttemptCount == 1)
        #expect(auth.errorMessage == nil)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)
        #expect(harness.store.status == .locked)
        #expect(harness.store.hasBiometricKeyStored)

        await auth.unlockWithBiometrics(store: harness.store)
        #expect(auth.errorMessage == nil)
        #expect(!auth.hasAttemptedAutoBiometricUnlock)

        harness.biometrics.attach(to: harness.keychainBackend)
        await auth.triggerAutoBiometricUnlockIfNeeded(store: harness.store)
        #expect(auth.biometricUnlockAttemptCount == 3)
        #expect(harness.store.status == .unlocked)
        #expect(
            AuthViewModel.describeError(KeychainStoreError.interactionNotAllowed)
                == "The keychain needs the app to be in front. Try again."
        )
    }

    @Test
    @MainActor
    func signInFocusProgressionChainsThroughFieldsToSubmit() {
        var currentField: SignInFocusField? = .serverUrl

        let afterServerOutcome = iOSSignInView.submitOutcome(after: currentField!, isLoading: false)
        #expect(afterServerOutcome == .focus(.email))
        currentField = iOSSignInView.nextFocusField(after: currentField!)
        #expect(currentField == .email)

        let afterEmailOutcome = iOSSignInView.submitOutcome(after: currentField!, isLoading: false)
        #expect(afterEmailOutcome == .focus(.masterPassword))
        currentField = iOSSignInView.nextFocusField(after: currentField!)
        #expect(currentField == .masterPassword)

        let afterPasswordWhileLoading = iOSSignInView.submitOutcome(after: currentField!, isLoading: true)
        #expect(afterPasswordWhileLoading == .ignore)

        let afterPasswordOutcome = iOSSignInView.submitOutcome(after: currentField!, isLoading: false)
        #expect(afterPasswordOutcome == .submit)
        currentField = iOSSignInView.nextFocusField(after: currentField!)
        #expect(currentField == nil)
    }

    @Test
    @MainActor
    func revealPasswordPreservesFocusOnlyWhenMasterPasswordIsFocused() {
        #expect(iOSSignInView.shouldPreserveMasterPasswordFocusOnRevealToggle(currentFocus: .masterPassword))
        #expect(!iOSSignInView.shouldPreserveMasterPasswordFocusOnRevealToggle(currentFocus: .serverUrl))
        #expect(!iOSSignInView.shouldPreserveMasterPasswordFocusOnRevealToggle(currentFocus: .email))
        #expect(!iOSSignInView.shouldPreserveMasterPasswordFocusOnRevealToggle(currentFocus: nil))
    }

    @Test
    @MainActor
    func performSignInRespectsLoadingGuardAndSavesRememberedAccountWhenUnlocked() async {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let auth = AuthViewModel()
        auth.serverUrl = "https://vw.focus-test.example"
        auth.email = "focus@example.com"
        auth.masterPassword = "MasterPassword!2026"
        auth.isLoading = true

        await iOSSignInView.performSignIn(
            store: harness.store,
            authViewModel: auth,
            userDefaults: harness.userDefaults
        )
        #expect(harness.store.status == .signedOut)

        auth.isLoading = false
        await iOSSignInView.performSignIn(
            store: harness.store,
            authViewModel: auth,
            userDefaults: harness.userDefaults
        )
        #expect(harness.store.status == .unlocked)

        let remembered = AuthViewModel()
        remembered.loadRememberedAccount(from: harness.userDefaults)
        #expect(remembered.serverUrl == "https://vw.focus-test.example")
        #expect(remembered.email == "focus@example.com")
    }

    @Test
    @MainActor
    func twoFactorCodeUsesTheNumberPadOnlyForSixDigitProviders() {
        let input = " 01-a2 34!5678"
        for provider in [FfiTwoFactorProvider.authenticator, .email] {
            let keyboard = iOSTwoFactorChallengeSheet.codeKeyboardType(for: provider)
            let code = iOSTwoFactorChallengeSheet.filteredCode(input, for: provider)
            #expect(keyboard == .numberPad)
            #expect(code == "012345")
        }
        let otherProviders: [FfiTwoFactorProvider] = [
            .duo, .yubiKey, .u2f, .remember, .organizationDuo, .webAuthn, .recoveryCode, .other(code: 42)
        ]
        for provider in otherProviders {
            let keyboard = iOSTwoFactorChallengeSheet.codeKeyboardType(for: provider)
            let code = iOSTwoFactorChallengeSheet.filteredCode(input, for: provider)
            #expect(keyboard == .numbersAndPunctuation)
            #expect(code == input)
        }
    }

    @Test
    @MainActor
    func queuedTwoFactorSubmissionCannotFollowProviderChangeCancellationOrNewChallenge() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true
        let auth = AuthViewModel()
        auth.email = "alice@example.com"
        auth.masterPassword = harness.engine.expectedMasterPassword
        await auth.signIn(store: harness.store)
        let sheet = iOSTwoFactorChallengeSheet(
            store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
        )
        auth.twoFactorCode = "12345"
        let incomplete = iOSTwoFactorSubmission(auth, store: harness.store)
        #expect(incomplete == nil)
        auth.twoFactorCode = "123456"
        let queuedSubmission = iOSTwoFactorSubmission(auth, store: harness.store)
        let queued = try #require(queuedSubmission)
        auth.errorMessage = "Previous attempt"
        sheet.selectProvider(.email)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(auth.errorMessage == nil)
        auth.twoFactorCode = "123456"
        await queued.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.engine.lastTwoFactorCode == nil)

        auth.selectedTwoFactorProvider = .authenticator
        auth.twoFactorChallenge = FfiTwoFactorChallenge(
            providers: [.authenticator], providerDataJson: "{}", error: nil, errorDescription: nil
        )
        await queued.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.engine.lastTwoFactorCode == nil)

        let cancelledSubmission = iOSTwoFactorSubmission(auth, store: harness.store)
        let cancelled = try #require(cancelledSubmission)
        auth.cancelTwoFactor()
        await cancelled.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.engine.lastTwoFactorCode == nil)
        #expect(auth.errorMessage == nil)
        #expect(harness.store.status == .signedOut)
    }

    @Test
    @MainActor
    func queuedTwoFactorSubmissionCannotCrossAccountsOrSurviveDismissal() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true
        let auth = AuthViewModel()
        auth.email = "alice@example.com"
        auth.masterPassword = harness.engine.expectedMasterPassword
        await auth.signIn(store: harness.store)
        let signIn = iOSSignInView(
            store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
        )
        auth.twoFactorCode = "123456"
        let originalServer = auth.serverUrl
        let originalEmail = auth.email
        let firstAttempt = iOSTwoFactorSubmission(auth, store: harness.store)
        let differentAccount = try #require(firstAttempt)
        auth.email = "bob@example.com"
        await differentAccount.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.engine.lastTwoFactorCode == nil)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(harness.store.status == .signedOut)

        auth.email = originalEmail
        auth.twoFactorCode = "123456"
        let secondAttempt = iOSTwoFactorSubmission(auth, store: harness.store)
        let differentServer = try #require(secondAttempt)
        auth.serverUrl = "https://other.example"
        await differentServer.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.engine.lastTwoFactorCode == nil)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(harness.store.status == .signedOut)

        auth.serverUrl = originalServer
        auth.twoFactorCode = "123456"
        let thirdAttempt = iOSTwoFactorSubmission(auth, store: harness.store)
        let dismissed = try #require(thirdAttempt)
        signIn.twoFactorPresentation.wrappedValue = false
        let shouldRefocus = await dismissed.perform(
            store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults
        )
        #expect(!shouldRefocus)
        #expect(harness.engine.lastTwoFactorCode == nil)
        #expect(!auth.isTwoFactorSheetPresented)
        #expect(auth.twoFactorChallenge == nil)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(auth.errorMessage == nil)
        #expect(harness.store.status == .signedOut)
    }

    @Test
    @MainActor
    func queuedTwoFactorSubmissionExpiresEvenWhenTheChallengeAndCodeRepeat() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true
        let auth = AuthViewModel()
        auth.email = "alice@example.com"
        auth.masterPassword = harness.engine.expectedMasterPassword
        await auth.signIn(store: harness.store)
        auth.twoFactorCode = "999999"
        let previousSubmission = iOSTwoFactorSubmission(auth, store: harness.store)
        let previous = try #require(previousSubmission)
        auth.cancelTwoFactor()

        await auth.signIn(store: harness.store)
        auth.twoFactorCode = "999999"
        let epoch = harness.store.sessionEpoch
        await previous.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.store.sessionEpoch == epoch)
        #expect(harness.engine.lastTwoFactorCode == nil)

        let currentSubmission = iOSTwoFactorSubmission(auth, store: harness.store)
        let current = try #require(currentSubmission)
        let rejected = await current.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(rejected)
        #expect(auth.twoFactorCode.isEmpty)
        #expect(auth.errorMessage != nil)

        auth.twoFactorCode = "999999"
        let reused = await current.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(!reused)
        let rejectedEpoch = epoch &+ 1
        #expect(harness.store.sessionEpoch == rejectedEpoch)
        #expect(!auth.twoFactorCode.isEmpty)
        #expect(harness.store.status == .signedOut)
    }

    @Test
    @MainActor
    func twoFactorSubmitRespectsLoadingGuardAndSavesRememberedAccountWhenUnlocked() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.requireTwoFactorOnFirstSignIn = true

        let auth = AuthViewModel()
        auth.serverUrl = "https://vw.twofactor-submit.example"
        auth.email = "twofactor@example.com"
        auth.masterPassword = "MasterPassword!2026"
        await auth.signIn(store: harness.store)
        #expect(auth.isTwoFactorSheetPresented)

        auth.twoFactorCode = "123456"
        let readySubmission = iOSTwoFactorSubmission(auth, store: harness.store)
        let attempt = try #require(readySubmission)
        auth.isLoading = true
        let busy = iOSTwoFactorSubmission(auth, store: harness.store)
        #expect(busy == nil)
        await attempt.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        #expect(harness.store.status == .signedOut)
        #expect(harness.engine.lastTwoFactorCode == nil)

        auth.isLoading = false
        auth.rememberDevice = false
        let verify = Task {
            await attempt.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        }
        let sixthDigit = Task {
            await attempt.perform(store: harness.store, authViewModel: auth, userDefaults: harness.userDefaults)
        }
        let verifyShouldRefocus = await verify.value
        let sixthDigitShouldRefocus = await sixthDigit.value
        #expect(!verifyShouldRefocus)
        #expect(!sixthDigitShouldRefocus)
        #expect(harness.store.status == .unlocked)
        #expect(harness.engine.syncCallCount == 1)
        #expect(harness.engine.lastRememberFlag == false)
        #expect(auth.errorMessage == nil)

        let remembered = AuthViewModel()
        remembered.loadRememberedAccount(from: harness.userDefaults)
        #expect(remembered.serverUrl == "https://vw.twofactor-submit.example")
        #expect(remembered.email == "twofactor@example.com")
    }
}
