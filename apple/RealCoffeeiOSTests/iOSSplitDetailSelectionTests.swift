import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSSplitDetailSelectionTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private static func signedInHarness() async throws -> iOSTestStoreHarness {
        var bank = iOSTestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123"
        )
        bank.reprompt = 1
        let harness = iOSTestStoreHarness.make()
        harness.engine.storedItems = [bank, iOSTestFixtures.login(id: "github", name: "GitHub")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        return harness
    }

    @MainActor
    private static func bank(in store: VaultStore) throws -> FfiVaultItem {
        try #require(store.items.first(where: { $0.id == "bank" }))
    }

    @MainActor
    private static func selectRow(
        _ id: String,
        replacing shown: String?,
        newDetailAppearsFirst: Bool,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) {
        viewModel.openVaultItemId = id
        if let shown {
            viewModel.keepVaultItemDetailSelected(id: shown, isVisible: true, store: store)
        }
        if newDetailAppearsFirst {
            viewModel.openItemDetail(id: id)
            if let shown {
                viewModel.hideItemDetail(id: shown, store: store)
            }
        } else {
            if let shown {
                viewModel.hideItemDetail(id: shown, store: store)
            }
            viewModel.openItemDetail(id: id)
        }
        viewModel.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
    }

    @MainActor
    private static func moveDetail(
        _ id: String,
        newDetailAppearsFirst: Bool,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) {
        if newDetailAppearsFirst {
            viewModel.openItemDetail(id: id)
            viewModel.hideItemDetail(id: id, store: store)
        } else {
            viewModel.hideItemDetail(id: id, store: store)
            viewModel.openItemDetail(id: id)
        }
        viewModel.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
    }

    @MainActor
    private static func revealWithMasterPassword(
        _ item: FfiVaultItem,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) async {
        viewModel.repromptPassword = masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: store))
        #expect(viewModel.revealedItem(item, store: store)?.login?.password == "bank-password-123")
    }

    @Test(arguments: [true, false])
    @MainActor
    func selectingAnotherRowInTheListReplacesTheDetailAndHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)

        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        Self.selectRow("github", replacing: "bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "github")
        #expect(!viewModel.isRevealed(bank, store: store))

        Self.selectRow("bank", replacing: "github", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        #expect(harness.pasteboard.string == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func lockingEmptiesTheDetailColumnAndItStaysEmptyAfterUnlock(detailHiddenBeforeLock: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
        if detailHiddenBeforeLock {
            viewModel.hideItemDetail(id: "bank", store: store)
            #expect(viewModel.selectedItemId == "bank")
        }

        try await store.lock()
        viewModel.closeLockedVault()
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.compactVaultPath.isEmpty)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        if !detailHiddenBeforeLock {
            viewModel.hideItemDetail(id: "bank", store: store)
        }
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.presentedEditorMode == nil)

        try await store.unlockWithPassword(Self.masterPassword)
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        let bankAfterUnlock = try Self.bank(in: store)
        #expect(!viewModel.isRevealed(bankAfterUnlock, store: store))

        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        #expect(viewModel.revealedItem(bankAfterUnlock, store: store) == nil)
        await Self.revealWithMasterPassword(bankAfterUnlock, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func switchingTabsKeepsTheSelectedItemButHidesTheRepromptItemAgain() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(!viewModel.isRevealed(bank, store: store))
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        #expect(harness.pasteboard.string == nil)

        viewModel.openItemDetail(id: "bank")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItem(in: store)?.id == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func hidingTheDetailUnderLargeTypeKeepsItVerifiedUntilLargeTypeCloses() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
        let password = try #require(viewModel.largeTypeField(id: "password", of: bank))

        viewModel.showInLargeType(password, of: bank, store: store)
        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.isRevealed(bank, store: store))

        viewModel.dismissLargeType()
        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(!viewModel.isRevealed(bank, store: store))
    }

    @Test(arguments: [true, false])
    @MainActor
    func goingFromRegularToCompactKeepsTheOpenItemPushedButHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        #expect(viewModel.compactVaultPath == ["bank"])
        Self.moveDetail("bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)

        #expect(viewModel.compactVaultPath == ["bank"])
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func goingFromCompactToRegularKeepsTheOpenItemInTheDetailColumnButHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        Self.moveDetail("bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)

        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func theCompactBackButtonClosesTheItemAndHidesTheRepromptItemAgain(
        detailReactsBeforeDisappearing: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.setCompactVaultPath([], store: store)
        if detailReactsBeforeDisappearing {
            viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
            viewModel.hideItemDetail(id: "bank", store: store)
        } else {
            viewModel.hideItemDetail(id: "bank", store: store)
            viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        }

        #expect(viewModel.compactVaultPath.isEmpty)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.selectedItemId == nil)
        #expect(!viewModel.isRevealed(bank, store: store))
    }

    @Test(arguments: [true, false])
    @MainActor
    func openingAnotherItemInWatchtowerDoesNotTakeTheVaultItemAway(compact: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        if compact {
            viewModel.setCompactVaultPath(["bank"], store: store)
            viewModel.openItemDetail(id: "bank")
        } else {
            Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        }
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.hideItemDetail(id: "bank", store: store)
        viewModel.openItemDetail(id: "github")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        viewModel.leaveItemDetail(id: "github", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.compactVaultPath == ["bank"])

        viewModel.openItemDetail(id: "bank")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func movingTheOpenItemToTrashKeepsItOpenAndDeletingItForGoodClosesIt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")

        await viewModel.softDelete(id: "bank", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.compactVaultPath == ["bank"])
        #expect(viewModel.selectedItemId == "bank")

        await viewModel.deletePermanently(id: "bank", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        viewModel.closeVaultItem(store: store)
        #expect(viewModel.compactVaultPath.isEmpty)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.selectedItemId == nil)
    }

    @Test
    @MainActor
    func restoringAnotherItemFromTheTrashListLetsTheRightPasswordUnlockTheShownItem() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        await viewModel.softDelete(id: "github", store: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)

        await viewModel.restore(id: "github", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)

        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }
}
