import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSItemDetailLayoutTests {
    @Test
    func footnoteCombinesEqualDisplayedTimesOnlyAndKeepsSingleAndDeletedDates() {
        var item = iOSTestFixtures.login(id: "login", name: "Northwind")
        let created = "2026-12-08T09:42:01.000Z"
        let updated = "2026-12-18T14:23:00.000Z"
        let deleted = "2026-12-20T09:00:00.000Z"
        let first = vaultDateDisplayText(created)
        let last = vaultDateDisplayText(updated)
        #expect(iOSItemDetailLayout(item: item).dateLines.isEmpty)
        item.creationDate = created
        #expect(iOSItemDetailLayout(item: item).dateLines == ["Created \(first)"])
        item.revisionDate = "2026-12-08T09:42:28Z"
        #expect(iOSItemDetailLayout(item: item).dateLines == ["Created and updated \(first)"])
        item.revisionDate = updated
        #expect(iOSItemDetailLayout(item: item).dateLines == ["Updated \(last)", "Created \(first)"])
        item.creationDate = nil
        #expect(iOSItemDetailLayout(item: item).dateLines == ["Updated \(last)"])
        item.deletedDate = deleted
        #expect(iOSItemDetailLayout(item: item).dateLines == ["Updated \(last)", "Deleted \(deleted)"])
    }

    @MainActor
    private func signedIn() async throws -> iOSTestStoreHarness {
        let harness = iOSTestStoreHarness.make()
        var gated = iOSTestFixtures.login(id: "gated", name: "Northwind", totp: "GEZDGNBVGY3TQOJQ")
        gated.reprompt = 1
        gated.creationDate = "2026-12-08T09:42:01.000Z"
        harness.engine.storedItems = [gated, iOSTestFixtures.login(id: "other", name: "Other")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        return harness
    }

    @MainActor
    private func select(_ id: String, in model: VaultSplitViewModel, store: VaultStore) throws -> iOSDetailAccess {
        model.openVaultItemId = id
        model.openItemDetail(id: id)
        let item = try #require(model.selectedItem(in: store))
        return iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true)
    }

    @Test
    @MainActor
    func fieldsAndRetainedActionsExpireOnSelectionChangeEvenIfTheSameItemIsReopened() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let gated = try select("gated", in: model, store: store)
        #expect(!gated.canReadFields)
        model.repromptPassword = "MasterPassword!2026"
        #expect(await model.submitRepromptPassword(for: gated.item, store: store))
        #expect(gated.canReadFields)
        let largeType = try #require(gated.largeTypeAction("password"))
        largeType()
        #expect(model.presentedLargeType(store: store) != nil)

        model.openVaultItemId = "other"
        #expect(!gated.canReadFields)
        let other = try select("other", in: model, store: store)
        #expect(other.canReadFields)
        largeType()
        #expect(model.selectedItemId == "other")
        #expect(model.presentedLargeType(store: store) == nil)
        #expect(!gated.canReadFields)
        let reopened = try select("gated", in: model, store: store)
        #expect(!reopened.canReadFields)
        #expect(!other.canReadFields)
        model.repromptPassword = "MasterPassword!2026"
        #expect(await model.submitRepromptPassword(for: reopened.item, store: store))
        #expect(reopened.canReadFields)
        largeType()
        #expect(model.presentedLargeType(store: store) == nil)
        #expect(!gated.canReadFields)
        #expect(gated.requestTrash() == nil)
        #expect(model.pendingTrash == nil)
    }

    @Test
    @MainActor
    func replacingTheShownItemWithAGatedRevisionInvalidatesOldActions() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let detail = try select("other", in: model, store: store)
        let largeType = try #require(detail.largeTypeAction("password"))
        let trash = try #require(detail.requestTrash())
        var updated = detail.item
        updated.reprompt = 1
        updated.login?.password = "replacement"
        _ = try await store.updateItem(updated)
        #expect(!detail.canReadFields)
        #expect(trash.confirm(store: store) == nil)
        largeType()
        #expect(model.presentedLargeType(store: store) == nil)
        let replacement = try select("other", in: model, store: store)
        #expect(!replacement.canReadFields)
        #expect(replacement.largeTypeAction("password") == nil)
    }

    @Test(arguments: ["gated", "other"])
    @MainActor
    func lockingExpiresActionsAndDismissesPendingTrashAcrossUnlock(id: String) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let access = try select(id, in: model, store: store)
        if id == "gated" {
            model.repromptPassword = "MasterPassword!2026"
            #expect(await model.submitRepromptPassword(for: access.item, store: store))
        }
        #expect(access.canReadFields)
        let request = try #require(access.requestTrash())
        try await store.lock()
        #expect(!access.canReadFields)
        #expect(request.confirm(store: store) == nil)
        model.closeLockedVault()
        #expect(model.pendingTrash == nil)
        try await store.unlockWithPassword("MasterPassword!2026")
        let reopened = try select(id, in: model, store: store)
        #expect(!access.canReadFields)
        #expect(reopened.canReadFields == (id == "other"))
        #expect(access.requestTrash() == nil)
        #expect(store.deletedItems.isEmpty)
    }

    @Test
    @MainActor
    func switchingSelectionDuringConfirmationCannotTrashTheNewItemOrConsumeItsRequest() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let first = try select("gated", in: model, store: store)
        #expect(!model.canEdit(first.item, store: store))
        let original = try #require(first.requestTrash())
        let second = try select("other", in: model, store: store)
        #expect(original.confirm(store: store) == nil)
        original.cancel()
        let replacement = try #require(second.requestTrash())
        original.cancel()
        #expect(original.confirm(store: store) == nil)
        #expect(model.pendingTrash?.id == "other")
        replacement.cancel()
        #expect(replacement.confirm(store: store) == nil)
        #expect(model.pendingTrash == nil)
        #expect(store.deletedItems.isEmpty)
    }

    @Test
    @MainActor
    func aReplacedOrDismissedRequestCannotConfirmOrCancelAnUnrelatedRequest() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let detail = try select("gated", in: model, store: store)
        let stale = try #require(detail.requestTrash())
        let other = try #require(store.items.first { $0.id == "other" })
        model.requestTrash(other, from: .list)
        #expect(stale.confirm(store: store) == nil)
        await stale.dismiss().value
        #expect(model.pendingTrash == PendingTrash(id: other.id, name: other.name, origin: .list))
        model.cancelTrash()
        let dismissed = try #require(detail.requestTrash())
        await dismissed.dismiss().value
        #expect(model.pendingTrash == nil)
        #expect(dismissed.confirm(store: store) == nil)
        #expect(store.deletedItems.isEmpty)
    }

    @Test
    @MainActor
    func aDelayedDismissalAndConfirmationCannotAffectASecondRequestForTheSameItem() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let detail = try select("other", in: model, store: store)
        let old = try #require(detail.requestTrash())
        let delayedDismissal = old.dismiss()
        model.cancelTrash()
        let current = try #require(detail.requestTrash())
        #expect(old.pending == nil)
        #expect(old.confirm(store: store) == nil)
        await delayedDismissal.value
        #expect(current.pending?.id == "other")
        current.cancel()
        #expect(model.pendingTrash == nil)
        #expect(store.deletedItems.isEmpty)
    }

    @Test(arguments: [true, false])
    @MainActor
    func confirmedTrashMovesOnlyTheOriginalItemRegardlessOfDismissalOrder(dismissFirst: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let detail = try select("gated", in: model, store: store)
        let confirmation = try #require(detail.requestTrash())
        let dismissal = dismissFirst ? confirmation.dismiss() : nil
        let movement = try #require(confirmation.confirm(store: store))
        #expect(confirmation.confirm(store: store) == nil)
        #expect(model.pendingTrash == nil)
        _ = try select("other", in: model, store: store)
        await (dismissal ?? confirmation.dismiss()).value
        await movement.value
        #expect(store.items.map(\.id) == ["other"])
        #expect(store.deletedItems.map(\.id) == ["gated"])
        #expect(model.selectedItemId == "other")
    }
}
