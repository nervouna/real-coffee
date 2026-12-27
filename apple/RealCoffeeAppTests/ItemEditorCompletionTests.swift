import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct ItemEditorCompletionTests {
    enum Interruption: CaseIterable, Sendable {
        case cancel, lock, signOut, storeSwitch, selection, selectionRoundTrip, navigationRoundTrip
        case replacementSheet, replacementItem, identicalRecreation
    }

    private func signedIn() async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        var item = TestFixtures.login(id: "one", name: "First")
        item.reprompt = 1
        harness.engine.storedItems = [item, TestFixtures.login(id: "two", name: "Second")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.invalid",
            masterPassword: UUID().uuidString
        )
        return harness
    }

    private func open(
        _ harness: TestStoreHarness,
        model: VaultSplitViewModel,
        creating: Bool
    ) async throws -> ItemEditorMode {
        let store = harness.store
        model.selectedItemId = "one"
        model.openVaultItemId = "one"
        let item = try #require(model.selectedItem(in: store))
        if creating {
            model.presentedEditorMode = .create(.login)
        } else {
            model.repromptPassword = harness.engine.expectedMasterPassword
            let approved = await model.submitRepromptPassword(for: item, store: store)
            #expect(approved)
            let opened = model.beginEditing(item, store: store)
            #expect(opened)
        }
        let mode = try #require(model.presentedEditorMode)
        mode.draft.bind(to: store)
        mode.draft.name = "Draft"
        return mode
    }

    @Test(arguments: [false, true], Interruption.allCases)
    func deliveredWritesNeverFinishARetiredPresentation(_ creating: Bool, interruption: Interruption) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let mode = try await open(harness, model: model, creating: creating)
        let gate = TrashMoveGate()
        defer { gate.open() }
        harness.engine.holdNextEditorSnapshot(at: gate)
        var completions = 0
        var dismissals = 0
        let write = Task { @MainActor in
            await mode.draft.saveIfCurrent(
                access: mode.access,
                store: store,
                onSaved: { saved in
                    completions += 1
                    model.selectedItemId = saved.id
                },
                dismiss: { dismissals += 1 }
            ) != nil
        }
        try await gate.waitUntilEntered()
        let delivered = harness.engine.storedItems.contains { $0.name == "Draft" }
        #expect(delivered)
        switch interruption {
        case .cancel:
            mode.draft.cancel()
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
        case .selection:
            model.selectedItemId = "two"
        case .selectionRoundTrip:
            model.selectedItemId = "two"
            model.selectedItemId = "one"
        case .navigationRoundTrip:
            model.openVaultItemId = "two"
            model.openVaultItemId = "one"
        case .replacementSheet:
            if creating {
                model.presentedEditorMode = .create(.login)
            } else {
                let item = try #require(model.selectedItem(in: store))
                let opened = model.beginEditing(item, store: store)
                #expect(opened)
            }
            #expect(model.presentedEditorMode?.id == mode.id)
            #expect(model.presentedEditorMode?.draft !== mode.draft)
        case .replacementItem:
            let index = try #require(harness.engine.storedItems.firstIndex { $0.name == "Draft" })
            harness.engine.storedItems[index].name = "Newer"
            try store.reloadItemsFromSharedStorage()
        case .identicalRecreation:
            let index = try #require(harness.engine.storedItems.firstIndex { $0.name == "Draft" })
            let saved = harness.engine.storedItems.remove(at: index)
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems.insert(saved, at: index)
            try store.reloadItemsFromSharedStorage()
            let sameContents = store.itemVersion(matching: saved) != nil
            #expect(sameContents)
        }
        let selection = model.selectedItemId
        let current = model.presentedEditorMode?.draft
        gate.open()
        let completed = await write.value
        #expect(!completed)
        #expect(completions == 0)
        #expect(dismissals == 0)
        #expect(model.selectedItemId == selection)
        #expect(model.presentedEditorMode?.draft === current)
    }

    @Test(arguments: [false, true])
    func aSaveCannotUseAnIdenticalRecreationDuringCredentialPublication(_ recreate: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let mode = try await open(harness, model: model, creating: false)
        let identities = harness.credentialIdentityStore
        await identities.holdReplacements()
        var savedCount = 0
        var dismissals = 0
        let write = mode.draft.submitSave(
            access: mode.access,
            store: store,
            onSaved: { _ in savedCount += 1 },
            dismiss: { dismissals += 1 }
        )
        do {
            let deadline = ContinuousClock.now + .seconds(10)
            while !(await identities.isHoldingReplacement) {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(5))
            }
            let published = try #require(store.itemVersion(for: "one"))
            if recreate {
                let saved = harness.engine.storedItems.removeFirst()
                try store.reloadItemsFromSharedStorage()
                harness.engine.storedItems.insert(saved, at: 0)
            } else {
                harness.engine.storedItems[1].favorite.toggle()
            }
            try store.reloadItemsFromSharedStorage()
            let current = try #require(store.itemVersion(for: "one"))
            #expect((current != published) == recreate)
        } catch {
            await identities.releaseReplacements()
            await write.value
            throw error
        }
        await identities.releaseReplacements()
        await write.value
        let expected = recreate ? 0 : 1
        #expect(savedCount == expected)
        #expect(dismissals == expected)
    }

    @Test(arguments: [false, true])
    func selectionChangesBeforeDispatchCannotSubmitTheOldButtonAction(_ creating: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let mode = try await open(harness, model: model, creating: creating)
        var callbacks = 0
        let queued = mode.draft.submitSave(
            access: mode.access,
            store: harness.store,
            onSaved: { _ in callbacks += 1 },
            dismiss: { callbacks += 1 }
        )
        model.selectedItemId = "two"
        model.selectedItemId = "one"
        await queued.value
        #expect(callbacks == 0)
        let written = harness.engine.storedItems.contains { $0.name == "Draft" }
        #expect(!written)
    }

    @Test(arguments: [false, true])
    func theCurrentDraftCanCompleteItsOwnPublishedWriteOnce(_ creating: Bool) async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let mode = try await open(harness, model: model, creating: creating)
        let initial = try #require(store.itemVersion(for: "one"))
        var completions = 0
        var dismissals = 0
        let result = await mode.draft.saveIfCurrent(
            access: mode.access,
            store: store,
            onSaved: { saved in
                completions += 1
                model.selectedItemId = saved.id
            },
            dismiss: {
                dismissals += 1
                model.presentedEditorMode = nil
            }
        )
        let saved = try #require(result)
        #expect(completions == 1)
        #expect(dismissals == 1)
        #expect(model.selectedItemId == saved.id)
        let published = store.itemVersion(matching: saved) != nil
        #expect(published)
        if creating {
            #expect(saved.id != "one")
        } else {
            #expect(saved.id == "one")
            let updated = try #require(store.itemVersion(for: saved.id))
            #expect(updated != initial)
        }
    }

    @Test
    func openingANewDraftFromTheSaveCallbackDoesNotDismissIt() async throws {
        let harness = try await signedIn()
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let mode = try await open(harness, model: model, creating: true)
        var dismissals = 0
        _ = await mode.draft.saveIfCurrent(
            access: mode.access,
            store: harness.store,
            onSaved: { _ in model.presentedEditorMode = .create(.login) },
            dismiss: { dismissals += 1 }
        )
        #expect(dismissals == 0)
        let next = try #require(model.presentedEditorMode)
        #expect(next.draft !== mode.draft)
    }
}
