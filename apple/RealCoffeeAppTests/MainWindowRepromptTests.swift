import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct MainWindowRepromptTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private static func signedInHarness(items: [FfiVaultItem]) async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = items
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        return harness
    }

    private static func repromptBank() -> FfiVaultItem {
        var bank = TestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ"
        )
        bank.notes = "bank-recovery-codes"
        bank.reprompt = 1
        return bank
    }

    @MainActor
    private static func item(_ id: String, in store: VaultStore) throws -> FfiVaultItem {
        try #require(store.items.first(where: { $0.id == id }))
    }

    @MainActor
    private static func expectHidden(_ item: FfiVaultItem, viewModel: VaultSplitViewModel, harness: TestStoreHarness) {
        let store = harness.store
        #expect(!viewModel.isRevealed(item, store: store))
        #expect(viewModel.revealedItem(item, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: item, store: store))
        #expect(viewModel.totpCode(for: item, store: store, timestampSecs: 59) == nil)
        #expect(!viewModel.copyTotp(of: item, store: store, timestampSecs: 59))
        #expect(harness.pasteboard.string(forType: .string) == nil)
        #expect(!viewModel.canEdit(item, store: store))
        #expect(!viewModel.beginEditing(item, store: store))
        #expect(viewModel.presentedEditorMode == nil)
    }

    @Test
    @MainActor
    func aRepromptItemStaysHiddenUntilTheRightMasterPasswordIsEntered() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "bank"
        let bank = try Self.item("bank", in: harness.store)

        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = "wrong-password"
        #expect(!(await viewModel.submitRepromptPassword(for: bank, store: harness.store)))
        #expect(viewModel.repromptErrorMessage != nil)
        #expect(viewModel.repromptPassword.isEmpty)
        #expect(harness.store.status == .unlocked)
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.repromptErrorMessage == nil)
        #expect(viewModel.repromptPassword.isEmpty)
        let revealed = try #require(viewModel.revealedItem(bank, store: harness.store))
        #expect(revealed.login?.password == "bank-password-123")
        #expect(revealed.notes == "bank-recovery-codes")
        #expect(viewModel.copySecret("bank-password-123", of: bank, store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "bank-password-123")
        #expect(viewModel.totpCode(for: bank, store: harness.store, timestampSecs: 59)?.code == "263420")
        #expect(viewModel.copyTotp(of: bank, store: harness.store, timestampSecs: 59))
        #expect(harness.pasteboard.string(forType: .string) == "263420")
        #expect(viewModel.beginEditing(bank, store: harness.store))
        #expect(viewModel.presentedEditorMode?.id == "edit-bank")
        #expect(harness.engine.verifyMasterPasswordCallCount == 2)
    }

    @Test
    @MainActor
    func selectingAnotherItemOrLockingHidesAVerifiedItemAgain() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.repromptBank(),
            TestFixtures.login(id: "github", name: "GitHub", password: "gh-password-123"),
        ])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "bank"
        let bank = try Self.item("bank", in: harness.store)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.isRevealed(bank, store: harness.store))

        viewModel.selectedItemId = "github"
        #expect(!viewModel.isRevealed(bank, store: harness.store))
        viewModel.selectedItemId = "bank"
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.isRevealed(bank, store: harness.store))

        try await harness.store.lock()
        #expect(!viewModel.isRevealed(bank, store: harness.store))
        try await harness.store.unlockWithPassword(Self.masterPassword)
        #expect(viewModel.selectedItemId == "bank")
        let bankAfterUnlock = try Self.item("bank", in: harness.store)
        Self.expectHidden(bankAfterUnlock, viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func aPasswordSubmittedForAnItemThatIsNotSelectedRevealsNothing() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.repromptBank(),
            TestFixtures.login(id: "github", name: "GitHub"),
        ])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "github"
        let bank = try Self.item("bank", in: harness.store)

        viewModel.repromptPassword = Self.masterPassword
        #expect(!(await viewModel.submitRepromptPassword(for: bank, store: harness.store)))
        viewModel.selectedItemId = "bank"
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func everyRepromptItemTypeIsHiddenBeforeVerification() async throws {
        var card = TestFixtures.card(id: "card", name: "Card")
        card.reprompt = 1
        var identity = TestFixtures.identity(id: "identity", name: "Passport")
        identity.reprompt = 1
        var note = TestFixtures.secureNote(
            id: "note",
            name: "Recovery",
            notes: "note-secret",
            fields: [FfiVaultField(name: "PIN", fieldType: .hidden, value: "9999", linkedId: nil)]
        )
        note.reprompt = 2
        let harness = try await Self.signedInHarness(items: [card, identity, note])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()

        for id in ["card", "identity", "note"] {
            viewModel.selectedItemId = id
            Self.expectHidden(try Self.item(id, in: harness.store), viewModel: viewModel, harness: harness)
        }
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
    }

    @Test
    @MainActor
    func itemsWithoutRepromptAreRevealedWithoutAMasterPassword() async throws {
        let harness = try await Self.signedInHarness(items: [
            TestFixtures.login(id: "github", name: "GitHub", password: "gh-password-123", totp: "GEZDGNBVGY3TQOJQ"),
        ])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "github"
        let github = try Self.item("github", in: harness.store)

        #expect(viewModel.revealedItem(github, store: harness.store)?.login?.password == "gh-password-123")
        #expect(viewModel.copySecret("gh-password-123", of: github, store: harness.store))
        #expect(harness.pasteboard.string(forType: .string) == "gh-password-123")
        #expect(viewModel.totpCode(for: github, store: harness.store, timestampSecs: 59)?.code == "263420")
        #expect(viewModel.beginEditing(github, store: harness.store))
        #expect(viewModel.presentedEditorMode?.id == "edit-github")
        #expect(harness.engine.verifyMasterPasswordCallCount == 0)
    }
}
