import AppKit
import Foundation
import RealCoffeeKit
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
                notes: "API key for prod",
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
        let copiedApiKey = vm.performPrimaryAction(store: harness.store)
        #expect(copiedApiKey)
        #expect(dismissCount == 2)
        #expect(harness.pasteboard.string(forType: .string) == "sk-live-secret-999")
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
        vm.onOpenInMainWindow = { openedItemIds.append($0) }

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

        #expect(vm.openSelectedInMainWindow(store: harness.store))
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
        await vm.prepareForPresentation(store: harness.store)

        #expect(vm.performPrimaryAction(store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")

        try await Task.sleep(for: .milliseconds(150))
        let copiedAfterDelay = harness.pasteboard.string(forType: .string)
        #expect(copiedAfterDelay != nil)
        #expect(copiedAfterDelay != "gh-password-123")
        #expect(copiedAfterDelay?.count == 6)
    }
}
