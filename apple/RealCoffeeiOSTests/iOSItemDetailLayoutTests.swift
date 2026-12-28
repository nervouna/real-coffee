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
        let access = iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true)
        return try #require(access)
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
        let gatedItem = try #require(gated.item)
        #expect(await model.submitRepromptPassword(for: gatedItem, store: store))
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
        let current = try #require(reopened.item)
        #expect(await model.submitRepromptPassword(for: current, store: store))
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
        var updated = try #require(detail.item)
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
            let current = try #require(access.item)
            #expect(await model.submitRepromptPassword(for: current, store: store))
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
        let item = try #require(first.item)
        #expect(!model.canEdit(item, store: store))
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
        model.requestTrash(other, from: .list, store: store)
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

    @Test
    @MainActor
    func aQueuedConfirmationCannotFollowARemovedAndRecreatedDetail() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        let detail = try select("gated", in: model, store: store)
        let confirmation = try #require(detail.requestTrash())
        let accepted = try #require(confirmation.confirm(store: store))
        let removed = harness.engine.storedItems.removeFirst()
        try store.reloadItemsFromSharedStorage()
        harness.engine.storedItems.insert(removed, at: 0)
        try store.reloadItemsFromSharedStorage()
        await accepted.value
        #expect(store.items.count == 2)
        #expect(store.deletedItems.isEmpty)
        #expect(!detail.isCurrent)
        #expect(model.selectedItemId == "gated")
    }

    @Test(arguments: [false, true])
    @MainActor
    func aDetailCannotPurgeAnItemUntilTheMoveHasSettled(fails: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        let original = try select("gated", in: model, store: store)
        let confirmation = try #require(original.requestTrash())
        let (signal, entered) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        harness.engine.beforeSoftDelete = {
            entered.yield(true)
            guard release.wait(timeout: .now() + 30) == .success else { throw POSIXError(.ETIMEDOUT) }
            if fails { throw FfiError.Network(message: "Synthetic failure") }
        }
        let accepted = try #require(confirmation.confirm(store: store))
        let completion = Task {
            defer { entered.finish() }
            await accepted.value
        }
        var iterator = signal.makeAsyncIterator()
        let held = await iterator.next()
        try #require(held == true)
        let detail = try select("gated", in: model, store: store)
        let item = try #require(detail.item)
        let deletion = PermanentDeletion()
        #expect(!detail.scope.canDeletePermanently)
        let premature = deletion.stage(item, in: store, detail: detail.scope)
        #expect(premature == nil)
        #expect(harness.engine.deleteItemCallCount == 0)
        release.signal()
        await completion.value
        let settled = try select("gated", in: model, store: store)
        if fails {
            #expect(!settled.scope.canDeletePermanently)
            #expect(store.deletedItems.isEmpty)
            #expect(harness.engine.deleteItemCallCount == 0)
        } else {
            #expect(settled.scope.canDeletePermanently)
            let current = try #require(settled.item)
            let pending = deletion.stage(current, in: store, detail: settled.scope)
            let request = try #require(pending)
            let deletionTask = try #require(deletion.confirm(request, in: store, using: model))
            _ = try select("other", in: model, store: store)
            await deletionTask.value
            #expect(harness.engine.deleteItemCallCount == 1)
            #expect(store.deletedItems.isEmpty)
            #expect(model.selectedItemId == "other")
        }
    }

    @Test
    @MainActor
    func navigationRoundTripCannotReviveTheOldDetailBeforeSelectionCatchesUp() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let detail = try select("gated", in: model, store: store)
        let item = try #require(detail.item)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        #expect(approved)
        let action = try #require(detail.largeTypeAction("password"))
        let removal = try #require(detail.requestTrash())
        model.openVaultItemId = "other"
        #expect(!detail.isCurrent)
        #expect(!detail.canReadFields)
        model.openVaultItemId = "gated"
        #expect(model.selectedItemId == "gated")
        #expect(!detail.isCurrent)
        #expect(removal.confirm(store: store) == nil)
        let current = try select("gated", in: model, store: store)
        #expect(!current.canReadFields)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let fresh = await model.submitRepromptPassword(for: item, store: store)
        #expect(fresh)
        action()
        let absent = model.presentedLargeType(store: store) == nil
        #expect(absent)
        #expect(current.canReadFields)
        #expect(store.deletedItems.isEmpty)
    }

    @Test
    @MainActor
    func metadataRoundTripKeepsApprovalButExpiresRetainedDetailActions() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        let detail = try select("gated", in: model, store: store)
        let item = try #require(detail.item)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        #expect(approved)
        let oldMenu = try #require(detail.largeTypeAction("password"))
        let oldTrash = try #require(detail.requestTrash())
        for _ in 0..<2 {
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        }
        let fresh = try select("gated", in: model, store: store)
        #expect(!detail.canReadFields)
        #expect(fresh.canReadFields)
        let unavailable = detail.item == nil
        #expect(unavailable)
        oldMenu()
        let absent = model.presentedLargeType(store: store) == nil
        #expect(absent)
        #expect(oldTrash.confirm(store: store) == nil)
        #expect(detail.requestTrash() == nil)
        #expect(fresh.requestTrash() != nil)
    }
}
