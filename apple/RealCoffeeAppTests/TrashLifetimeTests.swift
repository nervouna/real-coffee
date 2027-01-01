import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct TrashLifetimeTests {
    enum Move: CaseIterable, Equatable, Sendable {
        case softDelete, restore, permanent
    }

    enum Interruption: CaseIterable, Sendable {
        case lock, signOut, storeSwitch, selectionRoundTrip, navigationRoundTrip
    }

    private func signedIn() async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(id: "one", name: "First"),
            TestFixtures.login(id: "two", name: "Second"),
            TestFixtures.login(
                id: "trash", name: "Deleted", revisionDate: "2026-12-05T00:00:00Z", deletedDate: "2026-12-05T01:00:00Z"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.invalid",
            masterPassword: UUID().uuidString
        )
        return harness
    }

    @Test(arguments: Move.allCases, Interruption.allCases)
    func aFailureCannotRollBackANewerSelectionOrSession(_ move: Move, interruption: Interruption) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.trashMoveGate = gate
        harness.engine.trashMoveFailure = FfiError.Network(message: "Synthetic failure")
        model.selectedItemId = move == .permanent ? "trash" : "one"
        let task = Task {
            switch move {
            case .softDelete:
                await model.softDelete(id: "one", store: store)
            case .restore:
                await model.restore(id: "trash", store: store)
            case .permanent:
                await model.deletePermanently(id: "trash", store: store)
            }
        }
        try await gate.waitUntilEntered()
        let optimistic = model.selectedItemId
        let expected: String? = move == .restore ? "trash" : nil
        #expect(optimistic == expected)
        switch interruption {
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            try await store.signOut()
        case .storeSwitch:
            let other = try await signedIn()
            defer { other.cleanup() }
            #expect(store.sessionEpoch == other.store.sessionEpoch)
            _ = model.selectedItem(in: other.store)
            _ = model.selectedItem(in: store)
        case .selectionRoundTrip:
            model.selectedItemId = "two"
            model.selectedItemId = optimistic
        case .navigationRoundTrip:
            model.openVaultItemId = "two"
            model.openVaultItemId = nil
        }
        gate.open()
        await task.value
        #expect(model.selectedItemId == optimistic)
        #expect(model.errorMessage == nil)
    }

    @Test(arguments: [false, true])
    func aDetailCannotStageOrReuseDeletionAcrossARepeatedTrashMove(_ fails: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = "trash"
        let item = try #require(store.publishedItem(for: "trash"))
        let old = try #require(VaultDetailAccess(store: store, model: model, id: "trash"))
        let deletion = PermanentDeletion()
        let pending = try #require(deletion.stage(item, in: store, detail: old))
        let gate = TrashMoveGate()
        defer { gate.open() }
        let failure = FfiError.Network(message: "Synthetic failure")
        harness.engine.trashMoveGate = gate
        harness.engine.trashMoveFailure = fails ? failure : nil
        let move = Task { try await store.softDeleteItem(id: item.id) }
        try await gate.waitUntilEntered()
        let current = try #require(VaultDetailAccess(store: store, model: model, id: "trash"))
        let held = try #require(store.publishedItem(for: "trash"))
        #expect(!old.isCurrent)
        #expect(current.isCurrent)
        #expect(!current.canDeletePermanently)
        let premature = deletion.stage(held, in: store, detail: current)
        let hidden = pending.name(in: store) == nil
        #expect(premature == nil)
        #expect(hidden)
        #expect(deletion.confirm(pending, in: store, using: model) == nil)
        gate.open()
        if fails {
            await #expect(throws: failure) { try await move.value }
        } else {
            try await move.value
        }
        #expect(deletion.confirm(pending, in: store, using: model) == nil)
        harness.engine.trashMoveFailure = nil
        let settled = try #require(store.publishedItem(for: "trash"))
        let fresh = try #require(VaultDetailAccess(store: store, model: model, id: "trash"))
        #expect(fresh.canDeletePermanently)
        let request = try #require(deletion.stage(settled, in: store, detail: fresh))
        let presentation = deletion.presentation(for: request, in: store)
        #expect(presentation.wrappedValue)
        presentation.wrappedValue = false
        let accepted = try #require(deletion.confirm(request, in: store, using: model))
        model.selectedItemId = "two"
        await accepted.value
        #expect(model.selectedItemId == "two")
        #expect(store.deletedItems.isEmpty)
    }

    @Test
    func aStaleDetailCannotDismissOrConfirmANewerDeletionForTheSameRow() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "trash"
        let item = try #require(store.publishedItem(for: "trash"))
        let old = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let deletion = PermanentDeletion()
        let first = try #require(deletion.stage(item, in: store, detail: old))
        let stale = deletion.presentation(for: first, in: store)
        model.selectedItemId = "two"
        model.selectedItemId = "trash"
        #expect(!stale.wrappedValue)
        #expect(deletion.confirm(first, in: store, using: model) == nil)
        let fresh = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let second = try #require(deletion.stage(item, in: store, detail: fresh))
        stale.wrappedValue = false
        deletion.cancel(first)
        #expect(deletion.confirm(first, in: store, using: model) == nil)
        #expect(deletion.pending == second)
        let task = try #require(deletion.confirm(second, in: store, using: model))
        await task.value
        #expect(store.deletedItems.isEmpty)
    }

    @Test(arguments: [false, true])
    func aConfirmedRemovalCannotFollowAStoreRoundTrip(_ permanent: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let other = try await signedIn()
        defer { other.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let id = permanent ? "trash" : "one"
        model.selectedItemId = id
        let item = try #require(store.publishedItem(for: id))
        let access = try #require(VaultDetailAccess(store: store, model: model, id: id))
        let task: Task<Void, Never>
        if permanent {
            let deletion = PermanentDeletion()
            let request = try #require(deletion.stage(item, in: store, detail: access))
            task = try #require(deletion.confirm(request, in: store, using: model))
        } else {
            let request = try #require(model.requestTrash(item, from: .detail, store: store))
            task = try #require(model.confirmTrash(request, store: store))
        }
        _ = model.selectedItem(in: other.store)
        _ = model.selectedItem(in: store)
        await task.value
        #expect(store.deletedItems.count == 1)
        #expect(store.items.count == 2)
        #expect(model.selectedItemId == id)
    }

    @Test
    func aConfirmedDetailDeletionCannotOutliveAnIdenticalRollback() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "trash"
        let item = try #require(store.publishedItem(for: "trash"))
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let deletion = PermanentDeletion()
        let request = try #require(deletion.stage(item, in: store, detail: access))
        let queued = try #require(deletion.confirm(request, in: store, using: model))
        let failure = FfiError.Network(message: "Synthetic failure")
        harness.engine.trashMoveFailure = failure
        do {
            try await store.softDeleteItem(id: item.id)
            Issue.record("Expected a failed move")
        } catch let error as FfiError {
            #expect(error == failure)
        }
        await queued.value
        #expect(model.selectedItemId == item.id)
        #expect(model.errorMessage == nil)
        #expect(store.deletedItems.count == 1)
        #expect(!access.isCurrent)
    }
}
