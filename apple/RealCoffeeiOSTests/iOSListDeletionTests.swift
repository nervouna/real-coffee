import Dispatch
import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSListDeletionTests {
    private func signedIn() async throws -> iOSTestStoreHarness {
        let harness = iOSTestStoreHarness.make()
        let date = "2026-12-01T00:00:00Z"
        harness.engine.storedItems = [
            iOSTestFixtures.login(id: "first", name: "First", password: nil, deletedDate: date),
            iOSTestFixtures.login(id: "second", name: "Second", password: nil, deletedDate: date),
        ]
        try await signIn(harness)
        return harness
    }

    private func signIn(_ harness: iOSTestStoreHarness) async throws {
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: harness.engine.expectedMasterPassword
        )
    }

    @Test
    func cancelAndDismissKeepBothItemsAndInvalidateOldActions() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        let item = try #require(store.deletedItems.first)
        let cancelled = try #require(model.stage(item, in: store))
        let presentation = model.presentation(for: cancelled, in: store)
        #expect(presentation.wrappedValue)
        #expect(cancelled.name(in: store) == "First")
        model.cancel(cancelled)
        #expect(!presentation.wrappedValue)
        #expect(model.confirm(cancelled, in: store, using: split) == nil)

        let dismissed = try #require(model.stage(item, in: store))
        model.presentation(for: dismissed, in: store).wrappedValue = false
        #expect(model.pending == nil)
        #expect(model.confirm(dismissed, in: store, using: split) == nil)
        #expect(store.deletedItems.count == 2)
        #expect(harness.engine.deleteItemCallCount == 0)
    }

    @Test
    func aReplacementSurvivesStaleDismissalAndConfirmsItsOriginalRowOnce() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        let item = try #require(store.deletedItems.first)
        let old = try #require(model.stage(item, in: store))
        let oldPresentation = model.presentation(for: old, in: store)
        let current = try #require(model.stage(item, in: store))
        oldPresentation.wrappedValue = false
        model.cancel(old)
        #expect(model.confirm(old, in: store, using: split) == nil)
        #expect(model.pending == current)
        split.selectedItemId = "second"
        let task = try #require(model.confirm(current, in: store, using: split))
        #expect(model.pending == nil)
        #expect(model.confirm(current, in: store, using: split) == nil)
        await task.value
        #expect(harness.engine.deleteItemCallCount == 1)
        #expect(store.deletedItems.map(\.id) == ["second"])
        #expect(split.selectedItemId == "second")
    }

    @Test
    func aNewRequestInvalidatesAnEarlierQueuedDeletion() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let first = try #require(store.deletedItems.first)
        let second = try #require(store.deletedItems.last)
        let old = try #require(model.stage(first, in: store))
        let task = try #require(model.confirm(old, in: store, using: VaultSplitViewModel()))
        let current = try #require(model.stage(second, in: store))
        await task.value
        #expect(model.pending == current)
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(store.deletedItems.count == 2)
    }

    @Test
    func aCancelledTaskCannotSubmitTheConfirmedRequest() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let task = try #require(model.confirm(request, in: store, using: VaultSplitViewModel()))
        task.cancel()
        await task.value
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(store.deletedItems.count == 2)
    }

    @Test(arguments: [false, true])
    func lockingOrSigningOutHidesTheNameAndRejectsTheOldSession(signOut: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let items = store.deletedItems
        let item = try #require(items.first)
        let request = try #require(model.stage(item, in: store))
        let presentation = model.presentation(for: request, in: store)
        if signOut {
            try await store.signOut()
        } else {
            try await store.lock()
        }
        #expect(!presentation.wrappedValue)
        #expect(request.name(in: store) == nil)
        #expect(model.stage(item, in: store) == nil)
        if signOut {
            harness.engine.storedItems = items
            try await signIn(harness)
        } else {
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        }
        #expect(store.deletedItems.count == 2)
        #expect(!presentation.wrappedValue)
        #expect(model.confirm(request, in: store, using: VaultSplitViewModel()) == nil)
        #expect(harness.engine.deleteItemCallCount == 0)
    }

    @Test
    func restoringAnItemInvalidatesItsConfirmationAndRejectsAStaleRow() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let restored = try await store.restoreItem(id: item.id)
        #expect(request.name(in: store) == nil)
        #expect(model.confirm(request, in: store, using: VaultSplitViewModel()) == nil)
        #expect(model.stage(item, in: store) == nil)
        #expect(model.stage(restored, in: store) == nil)
        #expect(store.items.map(\.id) == [item.id])
        #expect(harness.engine.deleteItemCallCount == 0)
    }

    @Test(arguments: [nil, "2026-12-01T00:00:00Z"] as [String?], [false, true])
    func replacingContentWithoutARevisionChangeInvalidatesDeletion(revision: String?, queued: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        harness.engine.storedItems[0].revisionDate = revision
        try store.reloadItemsFromSharedStorage()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let presentation = model.presentation(for: request, in: store)
        try store.reloadItemsFromSharedStorage()
        #expect(presentation.wrappedValue)

        let task = queued ? model.confirm(request, in: store, using: split) : nil
        #expect((task != nil) == queued)
        harness.engine.storedItems[0].notes = "Different content"
        try store.reloadItemsFromSharedStorage()
        #expect(request.name(in: store) == nil)
        #expect(!presentation.wrappedValue)
        #expect(model.confirm(request, in: store, using: split) == nil)
        await task?.value
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(store.deletedItems.count == 2)
    }

    @Test(arguments: [false, true], [false, true])
    func restoringTheOriginalSnapshotCannotReviveARequest(removed: Bool, queued: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        let items = harness.engine.storedItems
        let item = try #require(items.first)
        let request = try #require(model.stage(item, in: store))
        let presentation = model.presentation(for: request, in: store)
        let task = queued ? model.confirm(request, in: store, using: split) : nil
        #expect((task != nil) == queued)

        if removed {
            harness.engine.storedItems.removeFirst()
        } else {
            harness.engine.storedItems[0].name = "Replacement"
        }
        try store.reloadItemsFromSharedStorage()
        harness.engine.storedItems = items
        try store.reloadItemsFromSharedStorage()

        #expect(!presentation.wrappedValue)
        #expect(request.name(in: store) == nil)
        #expect(model.confirm(request, in: store, using: split) == nil)
        await task?.value
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(store.deletedItems.count == 2)
        let fresh = try #require(model.stage(item, in: store))
        #expect(model.presentation(for: fresh, in: store).wrappedValue)
    }

    @Test(arguments: [false, true])
    func unrelatedEditsAndReorderingPreserveTheIntendedDeletion(queued: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let presentation = model.presentation(for: request, in: store)
        let task = queued ? model.confirm(request, in: store, using: split) : nil
        #expect((task != nil) == queued)

        harness.engine.storedItems[1].name = "Edited neighbor"
        harness.engine.storedItems.reverse()
        try store.reloadItemsFromSharedStorage()
        #expect(request.name(in: store) == item.name)
        if let task {
            await task.value
        } else {
            #expect(presentation.wrappedValue)
            let confirmed = try #require(model.confirm(request, in: store, using: split))
            await confirmed.value
        }
        #expect(harness.engine.deleteItemCallCount == 1)
        #expect(store.deletedItems.map(\.id) == ["second"])
        #expect(store.deletedItems.first?.name == "Edited neighbor")
    }

    @Test(arguments: [false, true])
    func anUnsettledTrashMoveRequiresAFreshConfirmationAfterSuccess(fails: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let split = VaultSplitViewModel()
        let item = try #require(store.deletedItems.first)
        let neighbor = try #require(store.deletedItems.last)
        let prior = try #require(model.stage(item, in: store))
        let other = iOSListDeletion()
        let unchanged = try #require(other.stage(neighbor, in: store))
        _ = try await store.restoreItem(id: item.id)

        let (signal, entered) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let failure = FfiError.Network(message: "synthetic failure")
        harness.engine.beforeSoftDelete = {
            entered.yield(true)
            guard release.wait(timeout: .now() + 30) == .success else { throw POSIXError(.ETIMEDOUT) }
            if fails { throw failure }
        }
        let move = Task {
            defer { entered.finish() }
            try await store.softDeleteItem(id: item.id)
        }
        var iterator = signal.makeAsyncIterator()
        let held = await iterator.next()
        try #require(held == true)
        let optimistic = try #require(store.deletedItems.first { $0.id == item.id })
        #expect(model.stage(optimistic, in: store) == nil)
        #expect(prior.name(in: store) == nil)
        #expect(other.presentation(for: unchanged, in: store).wrappedValue)
        #expect(harness.engine.deleteItemCallCount == 0)
        release.signal()
        if fails {
            await #expect(throws: failure) { try await move.value }
            #expect(store.items.map(\.id) == [item.id])
            #expect(model.stage(optimistic, in: store) == nil)
        } else {
            try await move.value
        }
        #expect(model.confirm(prior, in: store, using: split) == nil)
        #expect(other.presentation(for: unchanged, in: store).wrappedValue)
        #expect(harness.engine.deleteItemCallCount == 0)
        if !fails {
            let current = try #require(store.deletedItems.first { $0.id == item.id })
            let fresh = try #require(model.stage(current, in: store))
            let task = try #require(model.confirm(fresh, in: store, using: split))
            await task.value
            #expect(harness.engine.deleteItemCallCount == 1)
            #expect(store.deletedItems.map(\.id) == [neighbor.id])
        }
    }

    @Test
    func anIdenticalLookingMoveInvalidatesAQueuedConfirmationEvenOnRollback() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let failure = FfiError.Network(message: "synthetic failure")
        harness.engine.beforeSoftDelete = { throw failure }
        let task = try #require(model.confirm(request, in: store, using: VaultSplitViewModel()))
        do {
            try await store.softDeleteItem(id: item.id)
            Issue.record("Expected soft-delete failure")
        } catch let error as FfiError {
            #expect(error == failure)
        }
        await task.value
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(request.name(in: store) == nil)
        #expect(store.deletedItems.count == 2)
        #expect(model.stage(item, in: store) != nil)
    }

    @Test
    func aStaleRowWithACanonicallyEquivalentNameCannotStageDeletion() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        harness.engine.storedItems[0].name = "\u{e9}"
        try store.reloadItemsFromSharedStorage()
        let stale = try #require(store.deletedItems.first)
        harness.engine.storedItems[0].name = "e\u{301}"
        try store.reloadItemsFromSharedStorage()
        let current = try #require(store.deletedItems.first)
        #expect(stale.name == current.name)
        #expect(!stale.name.utf8.elementsEqual(current.name.utf8))
        #expect(model.stage(stale, in: store) == nil)
        #expect(model.stage(current, in: store) != nil)
    }

    @Test(arguments: [false, true])
    func revisionChangesInvalidatePresentedAndQueuedActions(queued: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = iOSListDeletion()
        let item = try #require(store.deletedItems.first)
        let request = try #require(model.stage(item, in: store))
        let split = VaultSplitViewModel()
        let task = queued ? model.confirm(request, in: store, using: split) : nil
        harness.engine.storedItems[0].revisionDate = "2026-12-02T00:00:00Z"
        try store.reloadItemsFromSharedStorage()
        #expect(request.name(in: store) == nil)
        #expect(model.confirm(request, in: store, using: split) == nil)
        await task?.value
        #expect(harness.engine.deleteItemCallCount == 0)
        #expect(store.deletedItems.count == 2)
    }
}
