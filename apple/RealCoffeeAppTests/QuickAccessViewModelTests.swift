import AppKit
import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite
struct QuickAccessViewModelTests {
    @Test
    @MainActor
    func lockedVaultAutoTriggersTouchIdAndFocusesSearchOnUnlock() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "github", name: "GitHub", username: "octocat", password: "gh-secret-password"),
            TestFixtures.login(id: "aws", name: "AWS Console", username: "admin", password: "aws-secret-password"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()

        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)

        #expect(vm.biometricUnlockAttemptCount == 1)
        #expect(harness.biometrics.callCount == 1)
        #expect(harness.store.status == .unlocked)
        #expect(vm.searchFocusRequestToken == 1)
        #expect(vm.searchResults(in: harness.store).count == 2)
        #expect(vm.selectedItemId != nil)
    }

    @Test
    @MainActor
    func failedTouchIdFallsBackToInlineMasterPassword() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "github", name: "GitHub"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await harness.store.lock()
        harness.biometrics.nextResult = .failure(.cancelled)

        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)

        #expect(harness.store.status == .locked)
        #expect(vm.passwordFocusRequestToken == 1)
        #expect(vm.errorMessage == nil)

        vm.unlockPassword = "wrong-password"
        await vm.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .locked)
        #expect(vm.errorMessage != nil)

        vm.unlockPassword = "MasterPassword!2026"
        await vm.unlockWithPassword(store: harness.store)
        #expect(harness.store.status == .unlocked)
        #expect(vm.unlockPassword.isEmpty)
        #expect(vm.searchFocusRequestToken == 1)
        #expect(vm.selectedItemId == "github")
    }

    @Test
    @MainActor
    func searchArrowNavigationAndPrimaryCopyWithDismiss() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(id: "alpha", name: "Alpha Service", username: "alpha-user", password: "alpha-password"),
            TestFixtures.login(id: "beta", name: "Beta Portal", username: "beta-user", password: "beta-password"),
            TestFixtures.secureNote(
                id: "openai-key",
                name: "OpenAI Production",
                notes: "Production token",
                fields: [
                    FfiVaultField(name: "Key ID", fieldType: .text, value: "key_prod_01", linkedId: nil),
                    FfiVaultField(name: "Secret", fieldType: .hidden, value: "sk-live-secret-999", linkedId: nil),
                ]
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        vm.onDismiss = {
            dismissCount += 1
        }

        await vm.prepareForPresentation(store: harness.store)
        let initialOrder = vm.searchResults(in: harness.store).map(\.id)
        #expect(initialOrder.count == 3)
        #expect(vm.selectedItemId == initialOrder.first)

        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[1])
        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[2])
        vm.moveSelectionDown(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[2])

        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[1])
        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[0])
        vm.moveSelectionUp(in: harness.store)
        #expect(vm.selectedItemId == initialOrder[0])

        vm.updateSearchQuery("beta", in: harness.store)
        #expect(vm.searchResults(in: harness.store).map(\.id) == ["beta"])
        #expect(vm.selectedItemId == "beta")

        let copiedLogin = vm.performPrimaryAction(store: harness.store)
        #expect(copiedLogin)
        #expect(dismissCount == 1)
        #expect(harness.pasteboard.string(forType: .string) == "beta-password")
        #expect(harness.pasteboard.types?.contains(.concealed) == true)

        vm.updateSearchQuery("openai", in: harness.store)
        #expect(vm.selectedItemId == "openai-key")
        let copiedSecret = vm.performPrimaryAction(store: harness.store)
        #expect(copiedSecret)
        #expect(dismissCount == 2)
        let copiedBody = harness.pasteboard.string(forType: .string) == "Production token"
        #expect(copiedBody)
        #expect(vm.toastMessage == "Copied Note")
    }

    @Test
    @MainActor
    func secureNoteWithHiddenFieldUsesOrdinarySecureNoteBranches() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let note = TestFixtures.secureNote(
            id: "openai-note",
            name: "OpenAI",
            notes: "OPENAI_ORG=org-1",
            fields: [
                FfiVaultField(name: "API Key", fieldType: .hidden, value: "sk-live-secret-999", linkedId: nil),
            ]
        )
        harness.engine.storedItems = [note]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)
        let writes = harness.pasteboard.changeCount
        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(!vm.copyPrimarySecret(store: harness.store))
        #expect(!vm.copyTotp(store: harness.store))
        #expect(harness.pasteboard.changeCount == writes)
        #expect(vm.copyUsernameOrLabel(store: harness.store))
        let copiedTitle = harness.pasteboard.string(forType: .string) == note.name
        #expect(copiedTitle)
        #expect(vm.toastMessage == "Copied Title")
    }

    @Test
    @MainActor
    func shortcutDispatchCopiesFieldsOpensMainWindowAndDismissesOnEsc() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "GEZDGNBVGY3TQOJQ"
            ),
            TestFixtures.login(
                id: "no-totp-login",
                name: "Plain Site",
                username: "plainuser",
                password: "plain-password",
                totp: nil
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        var openedItemIds: [String] = []
        vm.onDismiss = { dismissCount += 1 }
        let main = VaultSplitViewModel()
        vm.mainModel = main
        defer { withExtendedLifetime(main) {} }
        vm.onCommand = { [weak vm] command, target in
            guard command == .openInMainWindow, let id = target.source.version?.itemId else { return false }
            vm?.dismiss()
            openedItemIds.append(id)
            return true
        }

        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("github", in: harness.store)
        #expect(vm.selectedItemId == "totp-login")

        #expect(vm.copyUsernameOrLabel(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "octocat")
        #expect(dismissCount == 1)

        #expect(vm.copyPrimarySecret(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        #expect(dismissCount == 2)

        let selected = try #require(vm.selectedItem(in: harness.store))
        let expectedTotp = try #require(try harness.store.totpCode(for: selected, timestampSecs: 59))
        #expect(vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(harness.pasteboard.string(forType: .string) == expectedTotp.code)
        #expect(harness.pasteboard.string(forType: .string) == "263420")
        #expect(dismissCount == 3)

        #expect(vm.commandTarget(in: harness.store) == nil)
        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("github", in: harness.store)
        let selectedTarget = try #require(vm.commandTarget(in: harness.store))
        #expect(vm.perform(.openInMainWindow, target: selectedTarget, store: harness.store))
        #expect(openedItemIds == ["totp-login"])
        #expect(dismissCount == 4)

        vm.updateSearchQuery("plain", in: harness.store)
        #expect(vm.selectedItemId == "no-totp-login")
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(dismissCount == 4)
        #expect(vm.toastMessage != nil)

        vm.dismiss()
        #expect(dismissCount == 5)
        #expect(!vm.isPresented)
    }

    @Test
    @MainActor
    func returnAutoCopiesTotpAfterDelayWhenEnabled() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "JBSWY3DPEHPK3PXP"
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = true

        let vm = QuickAccessViewModel()
        vm.totpAutoCopyDelaySeconds = 0.05
        vm.onDismiss = { [weak vm] in vm?.handleDidDismiss() }
        await vm.prepareForPresentation(store: harness.store)

        #expect(vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        vm.handleDidDismiss()

        try await Task.sleep(for: .milliseconds(150))
        let copiedAfterDelay = harness.pasteboard.string(forType: .string)
        #expect(copiedAfterDelay != nil)
        #expect(copiedAfterDelay != "gh-password-123")
        #expect(copiedAfterDelay?.count == 6)
    }

    @Test
    @MainActor
    func repromptItemNeedsTheMasterPasswordBeforeEveryCopy() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        var bank = TestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ"
        )
        bank.reprompt = 1
        harness.engine.storedItems = [bank]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = false

        let vm = QuickAccessViewModel()
        var dismissCount = 0
        vm.onDismiss = { dismissCount += 1 }
        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.selectedItemId == "bank")
        let focusToken = vm.passwordFocusRequestToken

        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt == QuickAccessRepromptRequest(itemId: "bank", itemName: "Bank", action: .primary))
        #expect(vm.passwordFocusRequestToken == focusToken + 1)
        #expect(dismissCount == 0)

        vm.repromptPassword = "wrong-password"
        let wrongAccepted = await vm.submitRepromptPassword(store: harness.store)
        #expect(!wrongAccepted)
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.errorMessage != nil)
        #expect(vm.pendingReprompt?.action == .primary)
        #expect(harness.store.status == .unlocked)

        vm.repromptPassword = "MasterPassword!2026"
        let primaryCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(primaryCopied)
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        #expect(vm.pendingReprompt == nil)
        #expect(vm.repromptPassword.isEmpty)
        #expect(dismissCount == 1)

        harness.pasteboard.clearContents()
        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.action == .secret)
        vm.repromptPassword = "MasterPassword!2026"
        let secretCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(secretCopied)
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")

        harness.pasteboard.clearContents()
        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        #expect(vm.pendingReprompt?.action == .totp(timestampSecs: 59))
        vm.dismiss()
        #expect(vm.pendingReprompt == nil)
        vm.repromptPassword = "MasterPassword!2026"
        let copiedAfterDismissal = await vm.submitRepromptPassword(store: harness.store)
        #expect(!copiedAfterDismissal)
        #expect(harness.pasteboard.string(forType: .string) == nil)

        await vm.prepareForPresentation(store: harness.store)
        #expect(!vm.copyTotp(store: harness.store, timestampSecs: 59))
        vm.repromptPassword = "MasterPassword!2026"
        let totpCopied = await vm.submitRepromptPassword(store: harness.store)
        #expect(totpCopied)
        #expect(harness.pasteboard.string(forType: .string) == "263420")

        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.copyUsernameOrLabel(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-user")
        #expect(harness.engine.verifyMasterPasswordCallCount == 4)
    }

    @MainActor
    private static func presentRepromptLogin() async throws -> (TestStoreHarness, QuickAccessViewModel) {
        let harness = TestStoreHarness.make()
        var bank = TestFixtures.login(id: "bank", name: "Bank", username: "bank-user", password: "bank-password-123")
        bank.reprompt = 1
        harness.engine.storedItems = [
            bank,
            TestFixtures.login(id: "github", name: "GitHub", username: "octocat", password: "gh-password-123"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let vm = QuickAccessViewModel()
        await vm.prepareForPresentation(store: harness.store)
        return (harness, vm)
    }

    @MainActor
    private static func waitUntil(
        _ condition: @MainActor () -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Condition not met within 10 seconds", sourceLocation: sourceLocation)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private static func presentBiometricRepromptCopy() async throws -> (TestStoreHarness, QuickAccessViewModel) {
        let (harness, vm) = try await presentRepromptLogin()
        try await waitUntil { harness.store.canVerifyWithBiometrics }
        #expect(harness.store.canVerifyWithBiometrics)
        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(vm.pendingReprompt?.itemId == "bank")
        return (harness, vm)
    }

    @Test
    @MainActor
    func touchIDWithTheMatchingStoredKeyRunsThePendingCopy() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }

        #expect(await vm.submitRepromptBiometrics(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        #expect(vm.pendingReprompt == nil)
        #expect(vm.errorMessage == nil)
        #expect(!vm.isVerifyingReprompt)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == ["Copy from this item"])
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
    }

    @Test(arguments: [BiometricAuthError.cancelled, BiometricAuthError.userFallback])
    @MainActor
    func anAbandonedTouchIDPromptKeepsTheRequestPendingWithoutAnError(_ error: BiometricAuthError) async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        vm.repromptPassword = "Master"
        harness.keychainBackend.authenticationGate = { throw error }

        #expect(!(await vm.submitRepromptBiometrics(store: harness.store)))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.itemId == "bank")
        #expect(vm.errorMessage == nil)
        #expect(vm.repromptPassword == "Master")
        #expect(!vm.isVerifyingReprompt)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == ["Copy from this item"])
    }

    @Test
    @MainActor
    func aStoredKeyThatDoesNotMatchCopiesNothingAndShowsAnError() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        try harness.store.keychainStore.saveUserKey(Data(repeating: 0x55, count: 64))

        #expect(!(await vm.submitRepromptBiometrics(store: harness.store)))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.itemId == "bank")
        #expect(vm.errorMessage == "The stored biometric key does not match the unlocked vault.")
        #expect(!vm.isVerifyingReprompt)
        #expect(harness.keychainBackend.biometryOnlyReadReasons == ["Copy from this item"])
    }

    @Test
    @MainActor
    func dismissingThePanelWhileTheTouchIDReadIsHeldCopiesNothing() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        let store = harness.store

        harness.biometrics.holdNextRead()
        let verification = Task { @MainActor in
            await vm.submitRepromptBiometrics(store: store)
        }
        try await Self.waitUntil { harness.biometrics.callCount == 1 }
        #expect(vm.isVerifyingReprompt)
        vm.dismiss()
        harness.biometrics.releaseHeldRead(with: .success(()))

        #expect(!(await verification.value))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt == nil)
        #expect(vm.errorMessage == nil)
        #expect(!vm.isVerifyingReprompt)
    }

    @Test
    @MainActor
    func aNewCopyRequestWhileTheTouchIDReadIsHeldCopiesNothing() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        let store = harness.store

        harness.biometrics.holdNextRead()
        let verification = Task { @MainActor in
            await vm.submitRepromptBiometrics(store: store)
        }
        try await Self.waitUntil { harness.biometrics.callCount == 1 }
        #expect(!vm.copyPrimarySecret(store: store))
        #expect(vm.pendingReprompt?.action == .secret)
        harness.biometrics.releaseHeldRead(with: .success(()))

        #expect(!(await verification.value))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.action == .secret)
        #expect(vm.errorMessage == nil)
        #expect(!vm.isVerifyingReprompt)
    }

    @Test(arguments: [BiometricAuthError?.none, BiometricAuthError.cancelled, BiometricAuthError.failed("")])
    @MainActor
    func supersededTouchIDCannotFinishOrResetANewerPasswordCheck(_ failure: BiometricAuthError?) async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        let store = harness.store
        let itemId = try #require(vm.selectedItemId)
        let row = try #require(vm.rowTarget(for: itemId, store: store))
        let original = vm.repromptGeneration
        let writes = harness.pasteboard.changeCount
        let biometric = TrashMoveGate()
        let password = TrashMoveGate()
        defer {
            biometric.open()
            password.open()
        }
        harness.keychainBackend.authenticationGate = {
            biometric.pass()
            if let failure { throw failure }
        }
        harness.engine.repromptGate = password
        vm.repromptPassword = UUID().uuidString
        let first = Task { await vm.submitRepromptBiometrics(store: store) }
        try await biometric.waitUntilEntered()

        #expect(!vm.copy(.primary, store: store))
        #expect(!vm.copyPrimarySecret(store: store, target: row))
        #expect(!vm.copyUsernameOrLabel(store: store))
        #expect(!vm.copyTotp(store: store))
        #expect(vm.repromptGeneration == original)
        #expect(vm.isVerifyingReprompt)
        #expect(vm.toastMessage == nil)
        #expect(!vm.copyPrimarySecret(store: store))
        let replacement = vm.repromptGeneration
        try #require(replacement != original)
        #expect(vm.pendingReprompt?.action == .secret)
        #expect(vm.repromptPassword.isEmpty)
        try #require(!vm.isVerifyingReprompt)

        vm.repromptPassword = harness.engine.expectedMasterPassword
        let second = Task { await vm.submitRepromptPassword(store: store) }
        try await password.waitUntilEntered()
        biometric.open()
        #expect(!(await first.value))
        #expect(vm.isVerifyingReprompt)
        #expect(vm.repromptGeneration == replacement)
        #expect(vm.pendingReprompt?.action == .secret)
        let unchanged = vm.repromptPassword == harness.engine.expectedMasterPassword
        #expect(unchanged)
        #expect(vm.errorMessage == nil)
        #expect(vm.toastMessage == nil)
        #expect(harness.pasteboard.changeCount == writes)

        password.open()
        #expect(await second.value)
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(!vm.isVerifyingReprompt)
        #expect(vm.pendingReprompt == nil)
        #expect(harness.pasteboard.changeCount > writes)
    }

    @Test
    @MainActor
    func lockingWhileTheTouchIDReadIsHeldCopiesNothing() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        let store = harness.store

        harness.biometrics.holdNextRead()
        let verification = Task { @MainActor in
            await vm.submitRepromptBiometrics(store: store)
        }
        try await Self.waitUntil { harness.biometrics.callCount == 1 }
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        harness.biometrics.releaseHeldRead(with: .success(()))

        #expect(!(await verification.value))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(!vm.isVerifyingReprompt)
        #expect(store.status == .unlocked)
    }

    @Test
    @MainActor
    func withBiometricUnlockOffTouchIDCopiesNothingAndReadsNoKey() async throws {
        let (harness, vm) = try await Self.presentBiometricRepromptCopy()
        defer { harness.cleanup() }
        harness.store.isBiometricUnlockEnabled = false
        #expect(!harness.store.canVerifyWithBiometrics)

        #expect(!(await vm.submitRepromptBiometrics(store: harness.store)))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(vm.pendingReprompt?.itemId == "bank")
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        #expect(harness.biometrics.callCount == 0)
    }

    @Test
    @MainActor
    func theSearchQueryRejectsEditsWhileARepromptIsPending() async throws {
        let (harness, vm) = try await Self.presentRepromptLogin()
        defer { harness.cleanup() }

        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.performPrimaryAction(store: harness.store))
        #expect(vm.pendingReprompt?.itemId == "bank")
        vm.updateSearchQuery("MasterPassword!2026", in: harness.store)
        #expect(vm.searchQuery == "bank")
        #expect(vm.selectedItemId == "bank")

        vm.repromptPassword = "MasterPassword!2026"
        #expect(await vm.submitRepromptPassword(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")
        #expect(vm.selectedItemId == "github")

        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        vm.updateSearchQuery("MasterPassword!2026", in: harness.store)
        #expect(vm.searchQuery == "bank")
        vm.dismiss()
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")

        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.copyPrimarySecret(store: harness.store))
        await vm.prepareForPresentation(store: harness.store)
        vm.updateSearchQuery("git", in: harness.store)
        #expect(vm.searchQuery == "git")
        #expect(vm.pendingReprompt == nil)
    }

    @Test
    @MainActor
    func aPendingRepromptLeavesNoPlainTextFieldInThePanel() async throws {
        let (harness, vm) = try await Self.presentRepromptLogin()
        defer { harness.cleanup() }
        let hostingView = NSHostingView(rootView: QuickAccessView(store: harness.store, viewModel: vm))
        let window = QuickAccessPanel(
            contentRect: NSRect(origin: .zero, size: QuickAccessPanelController.defaultPanelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let beforePrompt = try await Self.renderedTextFields(in: hostingView)
        #expect(beforePrompt.count == 1)
        #expect(beforePrompt.allSatisfy { !($0 is NSSecureTextField) })
        await Self.waitForFocus(in: window, on: beforePrompt.first)
        #expect(Self.focusedTextField(in: window) === beforePrompt.first)

        vm.updateSearchQuery("bank", in: harness.store)
        #expect(!vm.performPrimaryAction(store: harness.store))
        let whilePending = try await Self.renderedTextFields(in: hostingView)
        #expect(whilePending.count == 1)
        #expect(whilePending.allSatisfy { $0 is NSSecureTextField })
        await Self.waitForFocus(in: window, on: whilePending.first)
        #expect(Self.focusedTextField(in: window) === whilePending.first)

        vm.dismiss()
        let afterDismissal = try await Self.renderedTextFields(in: hostingView)
        #expect(afterDismissal.count == 1)
        #expect(afterDismissal.allSatisfy { !($0 is NSSecureTextField) })
        await Self.waitForFocus(in: window, on: afterDismissal.first)
        #expect(Self.focusedTextField(in: window) === afterDismissal.first)
        withExtendedLifetime(window) {}
    }

    @Test
    @MainActor
    func focusMovedOffTheSearchFieldIsNotTakenBack() async throws {
        let (harness, vm) = try await Self.presentRepromptLogin()
        defer { harness.cleanup() }
        let hostingView = NSHostingView(rootView: QuickAccessView(store: harness.store, viewModel: vm))
        let window = QuickAccessPanel(
            contentRect: NSRect(origin: .zero, size: QuickAccessPanelController.defaultPanelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let fields = try await Self.renderedTextFields(in: hostingView)
        #expect(fields.count == 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while Self.focusedTextField(in: window) !== fields.first, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(Self.focusedTextField(in: window) === fields.first)

        #expect(window.makeFirstResponder(nil))
        try await Task.sleep(for: .milliseconds(300))
        #expect(Self.focusedTextField(in: window) == nil)
        withExtendedLifetime(window) {}
    }

    @MainActor
    private static func focusedTextField(in window: NSWindow) -> NSTextField? {
        if let editor = window.firstResponder as? NSText {
            return editor.delegate as? NSTextField
        }
        return window.firstResponder as? NSTextField
    }

    @MainActor
    private static func waitForFocus(in window: NSWindow, on field: NSTextField?) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while focusedTextField(in: window) !== field, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private static func renderedTextFields(in hostingView: NSView) async throws -> [NSTextField] {
        try await Task.sleep(for: .milliseconds(100))
        hostingView.layoutSubtreeIfNeeded()
        var found: [NSTextField] = []
        var pending: [NSView] = [hostingView]
        while let view = pending.popLast() {
            if let field = view as? NSTextField, field.isEditable {
                found.append(field)
            }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }

    @MainActor
    private static func presentTotpLogin() async throws -> (TestStoreHarness, QuickAccessViewModel) {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "totp-login",
                name: "GitHub",
                username: "octocat",
                password: "gh-password-123",
                totp: "JBSWY3DPEHPK3PXP"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        harness.store.autoCopyTotp = true

        let vm = QuickAccessViewModel()
        vm.totpAutoCopyDelaySeconds = 0.3
        vm.onDismiss = { [weak vm] in vm?.handleDidDismiss() }
        await vm.prepareForPresentation(store: harness.store)
        #expect(vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        vm.handleDidDismiss()
        return (harness, vm)
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterALockEvenWhenTheVaultIsUnlockedAgain() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        try await harness.store.lock()
        try await harness.store.unlockWithPassword("MasterPassword!2026")
        #expect(harness.store.status == .unlocked)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        withExtendedLifetime(vm) {}
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterSignOut() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        try await harness.store.signOut()
        let afterSignOut = harness.pasteboard.string(forType: .string)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == afterSignOut)
        withExtendedLifetime(vm) {}
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverRunsAfterThePanelIsDismissed() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        await vm.prepareForPresentation(store: harness.store)
        vm.dismiss()

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
    }

    @Test
    @MainActor
    func delayedTotpCopyNeverClobbersANewerPasteboardValue() async throws {
        let (harness, vm) = try await Self.presentTotpLogin()
        defer { harness.cleanup() }

        harness.pasteboard.clearContents()
        harness.pasteboard.setString("copied-by-the-user", forType: .string)

        try await Task.sleep(for: .milliseconds(700))
        #expect(harness.pasteboard.string(forType: .string) == "copied-by-the-user")
        withExtendedLifetime(vm) {}
    }
}
