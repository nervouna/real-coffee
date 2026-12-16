import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSRepromptGateTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private static func signedInHarness(items: [FfiVaultItem]) async throws -> iOSTestStoreHarness {
        let harness = iOSTestStoreHarness.make()
        harness.engine.storedItems = items
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        return harness
    }

    private static func repromptBank() -> FfiVaultItem {
        var bank = iOSTestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ",
            notes: "bank-recovery-codes"
        )
        bank.reprompt = 1
        return bank
    }

    private static func repromptCard() -> FfiVaultItem {
        var card = iOSTestFixtures.card(id: "card", name: "Visa")
        card.reprompt = 1
        return card
    }

    @MainActor
    private static func item(_ id: String, in store: VaultStore) throws -> FfiVaultItem {
        try #require(
            store.items.first(where: { $0.id == id })
                ?? store.deletedItems.first(where: { $0.id == id })
        )
    }

    @MainActor
    private static func expectCorrectPasswordUnlocks(
        _ id: String,
        viewModel: VaultSplitViewModel,
        harness: iOSTestStoreHarness
    ) async throws {
        let item = try Self.item(id, in: harness.store)
        #expect(viewModel.selectedItemId == id)
        Self.expectHidden(item, viewModel: viewModel, harness: harness)
        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: harness.store))
        #expect(viewModel.repromptErrorMessage == nil)
        let revealed = try #require(viewModel.revealedItem(item, store: harness.store))
        #expect(revealed.login?.password == "bank-password-123")
    }

    @MainActor
    private static func reveal(_ id: String, viewModel: VaultSplitViewModel, harness: iOSTestStoreHarness) async throws {
        let item = try Self.item(id, in: harness.store)
        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: harness.store))
        #expect(viewModel.isRevealed(item, store: harness.store))
    }

    @MainActor
    private static func expectHidden(_ item: FfiVaultItem, viewModel: VaultSplitViewModel, harness: iOSTestStoreHarness) {
        let store = harness.store
        #expect(!viewModel.isRevealed(item, store: store))
        #expect(viewModel.revealedItem(item, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: item, store: store))
        #expect(viewModel.totpCode(for: item, store: store, timestampSecs: 59) == nil)
        #expect(!viewModel.copyTotp(of: item, store: store, timestampSecs: 59))
        #expect(harness.pasteboard.string == nil)
        #expect(!viewModel.canEdit(item, store: store))
    }

    @Test
    @MainActor
    func openingAnItemDetailSelectsItAndLeavingItClearsTheSelection() {
        let viewModel = VaultSplitViewModel()

        viewModel.openItemDetail(id: "bank")
        #expect(viewModel.selectedItemId == "bank")

        viewModel.openItemDetail(id: "github")
        #expect(viewModel.selectedItemId == "github")

        viewModel.closeItemDetail(id: "bank")
        #expect(viewModel.selectedItemId == "github")

        viewModel.closeItemDetail(id: "github")
        #expect(viewModel.selectedItemId == nil)
    }

    @Test
    @MainActor
    func anOpenedRepromptItemStaysHiddenUntilTheRightMasterPasswordIsEntered() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        let bank = try Self.item("bank", in: harness.store)

        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = "wrong-password"
        #expect(!(await viewModel.submitRepromptPassword(for: bank, store: harness.store)))
        #expect(viewModel.repromptErrorMessage != nil)
        #expect(viewModel.repromptPassword.isEmpty)
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.repromptErrorMessage == nil)
        let revealed = try #require(viewModel.revealedItem(bank, store: harness.store))
        #expect(revealed.login?.password == "bank-password-123")
        #expect(viewModel.copySecret("bank-password-123", of: bank, store: harness.store))
        #expect(harness.pasteboard.string == "bank-password-123")
        #expect(viewModel.totpCode(for: bank, store: harness.store, timestampSecs: 59)?.code == "263420")
    }

    @Test
    @MainActor
    func openingAnotherItemOrLockingHidesTheRevealedItemAgain() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.repromptBank(),
            iOSTestFixtures.login(id: "github", name: "GitHub"),
        ])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        let bank = try Self.item("bank", in: harness.store)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.isRevealed(bank, store: harness.store))

        viewModel.openItemDetail(id: "github")
        viewModel.closeItemDetail(id: "bank")
        #expect(!viewModel.isRevealed(bank, store: harness.store))
        viewModel.closeItemDetail(id: "github")
        viewModel.openItemDetail(id: "bank")
        Self.expectHidden(bank, viewModel: viewModel, harness: harness)

        viewModel.repromptPassword = Self.masterPassword
        #expect(await viewModel.submitRepromptPassword(for: bank, store: harness.store))
        #expect(viewModel.isRevealed(bank, store: harness.store))

        try await harness.store.lock()
        #expect(!viewModel.isRevealed(bank, store: harness.store))
        try await harness.store.unlockWithPassword(Self.masterPassword)
        let bankAfterUnlock = try Self.item("bank", in: harness.store)
        Self.expectHidden(bankAfterUnlock, viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func movingAShownItemToTrashKeepsItSelectedAndTheRightPasswordUnlocksIt() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        try await Self.reveal("bank", viewModel: viewModel, harness: harness)

        await viewModel.softDelete(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)

        #expect(harness.store.deletedItems.contains(where: { $0.id == "bank" }))
        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func aFailedMoveToTrashOrPermanentDeleteLeavesTheShownItemSelected() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")

        harness.engine.currentStatus = .locked
        await viewModel.softDelete(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)
        await viewModel.deletePermanently(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)
        harness.engine.currentStatus = .unlocked
        #expect(viewModel.errorMessage != nil)

        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func aPermanentlyDeletedItemIsNotSelectedAgain() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")

        await viewModel.deletePermanently(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)

        #expect(viewModel.selectedItemId == nil)
    }

    @Test
    @MainActor
    func restoringAShownItemKeepsItSelectedAndTheRightPasswordUnlocksIt() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")

        await viewModel.softDelete(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)
        await viewModel.restore(id: "bank", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)

        #expect(harness.store.items.contains(where: { $0.id == "bank" }))
        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func coveringARevealedDetailWithLargeTypeKeepsItSelectedAndVerified() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        try await Self.reveal("bank", viewModel: viewModel, harness: harness)
        let bank = try Self.item("bank", in: harness.store)
        let password = try #require(viewModel.largeTypeField(id: "password", of: bank))

        viewModel.showInLargeType(password, of: bank, store: harness.store)
        viewModel.leaveItemDetail(id: "bank", store: harness.store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.presentedLargeType(store: harness.store) == LargeTypeValue(label: "Password", value: "bank-password-123"))
        #expect(viewModel.isRevealed(bank, store: harness.store))

        viewModel.dismissLargeType()
        viewModel.leaveItemDetail(id: "bank", store: harness.store)
        #expect(viewModel.selectedItemId == nil)
        #expect(!viewModel.isRevealed(bank, store: harness.store))
    }

    @Test(arguments: [true, false])
    @MainActor
    func returningToAnItemAfterAnotherDetailWasPushedLetsTheRightPasswordUnlockIt(
        returningAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.repromptBank(),
            iOSTestFixtures.login(id: "github", name: "GitHub"),
        ])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        try await Self.reveal("bank", viewModel: viewModel, harness: harness)

        viewModel.openItemDetail(id: "github")
        viewModel.closeItemDetail(id: "bank")
        viewModel.keepItemDetailSelected(id: "bank", isVisible: false, store: harness.store)
        #expect(viewModel.selectedItemId == "github")

        if returningAppearsFirst {
            viewModel.openItemDetail(id: "bank")
            viewModel.closeItemDetail(id: "github")
        } else {
            viewModel.closeItemDetail(id: "github")
            viewModel.keepItemDetailSelected(id: "github", isVisible: false, store: harness.store)
            viewModel.keepItemDetailSelected(id: "bank", isVisible: false, store: harness.store)
            #expect(viewModel.selectedItemId == nil)
            viewModel.openItemDetail(id: "bank")
        }
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)

        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func aCoveredDetailDoesNotTakeTheSelectionFromTheShownOne() async throws {
        var github = iOSTestFixtures.login(id: "github", name: "GitHub", password: "bank-password-123")
        github.reprompt = 1
        let harness = try await Self.signedInHarness(items: [Self.repromptBank(), github])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        viewModel.openItemDetail(id: "github")
        viewModel.closeItemDetail(id: "bank")

        await viewModel.softDelete(id: "github", store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: false, store: harness.store)
        viewModel.keepItemDetailSelected(id: "github", isVisible: true, store: harness.store)

        try await Self.expectCorrectPasswordUnlocks("github", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func lockingClearsTheSelectionAndAfterUnlockTheRightPasswordUnlocksTheShownItem() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")
        try await Self.reveal("bank", viewModel: viewModel, harness: harness)

        try await harness.store.lock()
        viewModel.selectedItemId = nil
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)
        #expect(viewModel.selectedItemId == nil)

        try await harness.store.unlockWithPassword(Self.masterPassword)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)

        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func syncingWhileAnItemIsShownKeepsItSelectedAndTheRightPasswordUnlocksIt() async throws {
        let harness = try await Self.signedInHarness(items: [Self.repromptBank()])
        defer { harness.cleanup() }
        let viewModel = VaultSplitViewModel()
        viewModel.openItemDetail(id: "bank")

        await viewModel.sync(store: harness.store)
        viewModel.keepItemDetailSelected(id: "bank", isVisible: true, store: harness.store)
        #expect(harness.engine.syncCallCount > 0)

        try await Self.expectCorrectPasswordUnlocks("bank", viewModel: viewModel, harness: harness)
    }

    @Test
    @MainActor
    func theListQuickCopyOffersNoSecretOfARepromptItem() {
        #expect(iOSVaultRowAppearance.quickSecret(for: Self.repromptBank()) == nil)
        #expect(iOSVaultRowAppearance.quickSecret(for: Self.repromptCard()) == nil)

        let github = iOSTestFixtures.login(id: "github", name: "GitHub", password: "github-password")
        let secret = iOSVaultRowAppearance.quickSecret(for: github)
        #expect(secret?.label == "Password")
        #expect(secret?.value == "github-password")

        let card = iOSTestFixtures.card(id: "visa", name: "Visa", last4: "4242")
        #expect(iOSVaultRowAppearance.quickSecret(for: card)?.value == "4111111111114242")
    }

    @Test
    @MainActor
    func theListHidesTheSubtitleOfANonLoginRepromptItem() {
        #expect(iOSVaultRowAppearance.subtitle(of: Self.repromptCard()) == nil)
        #expect(iOSVaultRowAppearance.subtitle(of: Self.repromptBank()) == VaultItemSubtitle.text(for: Self.repromptBank()))
        let card = iOSTestFixtures.card(id: "visa", name: "Visa")
        #expect(iOSVaultRowAppearance.subtitle(of: card) == VaultItemSubtitle.text(for: card))
        #expect(iOSVaultRowAppearance.subtitle(of: card) != nil)
    }
}
