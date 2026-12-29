import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct ItemEditorCommandTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        var focused = true
        var keyMarker: NSView?

        var store: VaultStore { harness.store }

        init() async throws {
            var item = TestFixtures.login(
                id: "one",
                name: "First",
                password: UUID().uuidString,
                uri: "https://example.invalid",
                folderId: "work",
                notes: "Caf\u{e9}\r\n",
                fields: [
                    FfiVaultField(name: "Hidden", fieldType: .hidden, value: "Caf\u{e9}", linkedId: nil),
                    FfiVaultField(name: "Preserved", fieldType: .other(code: 9), value: "Label", linkedId: 7),
                ]
            )
            item.login?.uris[0].matchType = 2
            item.reprompt = 1
            harness.engine.storedItems = [item, TestFixtures.login(id: "two", name: "Second")]
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid",
                email: "editor@example.invalid",
                masterPassword: UUID().uuidString
            )
            model.selectedItemId = "one"
        }

        func open(_ mode: ItemEditorMode, folder: String? = nil) -> ItemEditorSession {
            model.presentedEditorMode = mode
            return session(mode, folder: folder)
        }

        func edit() async throws -> ItemEditorSession {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = harness.engine.expectedMasterPassword
            let verified = await model.submitRepromptPassword(for: item, store: store)
            try #require(verified)
            let opened = model.beginEditing(item, store: store)
            try #require(opened)
            return session(try #require(model.presentedEditorMode))
        }

        private func session(_ mode: ItemEditorMode, folder: String? = nil) -> ItemEditorSession {
            ItemEditorSession(store: store, model: model, mode: mode, initialFolderId: folder) { [weak self] marker in
                guard let self, focused else { return false }
                return keyMarker == nil || keyMarker === marker
            }
        }

        func cleanup() {
            model.presentedEditorMode = nil
            harness.cleanup()
        }
    }

    @Test
    func newAndRevertedDraftsDismissWithoutAPrompt() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        for kind in VaultItemKind.allCases {
            let editor = f.open(kind.mode, folder: "initial")
            let draft = editor.draft
            #expect(!editor.hasChanges)
            draft.folderId = "other"
            #expect(editor.hasChanges)
            draft.folderId = "initial"
            draft.favorite = true
            #expect(editor.hasChanges)
            draft.favorite = false
            draft.reprompt = true
            #expect(editor.hasChanges)
            draft.reprompt = false
            draft.notes = " "
            #expect(editor.hasChanges)
            draft.notes = ""
            editor.addField()
            let field = try #require(draft.customFields.first)
            #expect(editor.hasChanges)
            draft.removeCustomField(id: field.id)
            #expect(!editor.hasChanges)
            editor.cancel()
            #expect(f.model.presentedEditorMode == nil)
            #expect(editor.confirmation == nil)
        }
    }

    @Test
    func editedFieldsUseExactBytesAndIgnoreTransientRowIdentifiers() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = try await f.edit()
        let draft = editor.draft
        #expect(!editor.hasChanges)
        draft.notes = "Cafe\u{301}\r\n"
        #expect(editor.hasChanges)
        draft.notes = "Caf\u{e9}\n"
        #expect(editor.hasChanges)
        draft.notes = "Caf\u{e9}\r\n"
        draft.customFields[0].value = "Cafe\u{301}"
        #expect(editor.hasChanges)
        draft.customFields[0] = EditableCustomField(name: "Hidden", fieldType: .hidden, value: "Caf\u{e9}")
        #expect(!editor.hasChanges)
        draft.customFields[0].fieldType = .text
        #expect(editor.hasChanges)
        draft.customFields[0].fieldType = .hidden
        draft.customFields[1].linkedId = nil
        #expect(editor.hasChanges)
        draft.customFields[1].linkedId = 7
        draft.loginUris = [EditableLoginUri(uri: "https://example.invalid")]
        #expect(editor.hasChanges)
        draft.loginUris[0].matchType = 2
        #expect(!editor.hasChanges)
        editor.addWebsite()
        #expect(editor.hasChanges)
        draft.loginUris.removeLast()
        let sheet = ItemEditorSheet.presentation(.constant(editor))
        sheet.wrappedValue = nil
        #expect(f.model.presentedEditorMode == nil)
    }

    @Test
    func typeSpecificValuesParticipateInTheDirtyCheck() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        let draft = editor.draft
        draft.cipherType = .card
        #expect(editor.hasChanges)
        draft.cardNumber = "51"
        draft.cipherType = .login
        #expect(editor.hasChanges)
        draft.cardNumber = ""
        #expect(!editor.hasChanges)
        let identity = f.open(.create(.identity))
        identity.draft.identityPassportNumber = UUID().uuidString
        #expect(identity.hasChanges)
        identity.draft.identityPassportNumber = ""
        #expect(!identity.hasChanges)
        let api = f.open(.createApiCredential)
        api.draft.expiry = "2031-01-01"
        #expect(api.hasChanges)
        api.draft.expiry = nil
        #expect(!api.hasChanges)
        let ssh = f.open(.create(.sshKey))
        ssh.draft.setSshPrivateKey(UUID().uuidString)
        #expect(ssh.hasChanges)
        ssh.draft.clearSshKey()
        #expect(!ssh.hasChanges)
    }

    @Test
    func cancelEscapeAndSheetCloseRequireExplicitCurrentDiscard() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.secureNote))
        editor.draft.notes = "Draft"
        editor.cancel()
        let first = try #require(editor.confirmation)
        #expect(editor.save() == nil)
        let lateDismissal = editor.dismissPrompt(first)
        editor.keepEditing(first)
        #expect(editor.confirmation == nil)
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        let sheet = ItemEditorSheet.presentation(.constant(editor))
        sheet.wrappedValue = nil
        let second = try #require(editor.confirmation)
        await lateDismissal.value
        #expect(first != second)
        editor.discard(first)
        #expect(editor.confirmation == second)
        editor.keepEditing(second)
        #expect(editor.hasChanges)
        editor.cancel()
        let last = try #require(editor.confirmation)
        let earlyDismissal = editor.dismissPrompt(last)
        editor.discard(last)
        await earlyDismissal.value
        #expect(editor.draft.isClosed)
        #expect(f.model.presentedEditorMode == nil)
        let another = f.open(.create(.secureNote))
        editor.discard(last)
        sheet.wrappedValue = nil
        #expect(f.model.presentedEditorMode?.draft === another.draft)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func commandsAreScopedToTheActiveEditorAndSupportedFields() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        editor.draft.name = "Draft"
        f.focused = false
        #expect(!editor.accepts(.save))
        #expect(editor.save() == nil)
        editor.cancel()
        editor.addWebsite()
        editor.addField()
        editor.openGenerator()
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        #expect(editor.generator == nil)
        #expect(editor.draft.loginUris.count == 1)
        #expect(editor.draft.customFields.isEmpty)
        f.focused = true
        #expect(editor.websiteTitle == "Add Website")
        editor.addWebsite()
        editor.addField()
        #expect(editor.draft.loginUris.count == 2)
        #expect(editor.draft.customFields.count == 1)
        let note = f.open(.create(.secureNote))
        #expect(editor.save() == nil)
        #expect(note.websiteTitle == nil)
        #expect(!note.permits(.generator))
        note.addWebsite()
        note.openGenerator()
        #expect(note.draft.loginUris.isEmpty)
        #expect(note.generator == nil)
        note.addField()
        #expect(note.draft.customFields.count == 1)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }

    @Test(arguments: [false, true])
    func generatorInsertsOnlyOnExplicitUseInTheSameDraft(api: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(api ? .createApiCredential : .create(.login))
        #expect(editor.websiteTitle == (api ? "Add Endpoint" : "Add Website"))
        let old = UUID().uuidString
        let generated = UUID().uuidString
        editor.draft.loginPassword = old
        editor.openGenerator()
        let cancelled = try #require(editor.generator)
        #expect(editor.save() == nil)
        editor.cancel()
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        editor.closeGenerator(cancelled)
        editor.openGenerator()
        let current = try #require(editor.generator)
        editor.closeGenerator(cancelled)
        editor.insert(generated, from: cancelled)
        let unchanged = editor.draft.loginPassword == old
        #expect(unchanged)
        f.keyMarker = editor.marker
        editor.insert(generated, from: current)
        f.keyMarker = editor.generatorMarker
        editor.insert("", from: current)
        let ignored = editor.draft.loginPassword == old
        #expect(ignored)
        editor.insert(generated, from: current)
        editor.insert(old, from: current)
        let inserted = editor.draft.loginPassword == generated
        #expect(inserted)
        #expect(editor.hasChanges)
        #expect(editor.generator == nil)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func syncedOrReselectedItemCannotReceiveGeneratorOrSaveActions() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = try await f.edit()
        editor.openGenerator()
        let pending = try #require(editor.generator)
        f.harness.engine.storedItems[0].login?.password = UUID().uuidString
        try f.store.reloadItemsFromSharedStorage()
        #expect(editor.draftState == .requiresVerification)
        #expect(!editor.canUse(pending))
        editor.insert(UUID().uuidString, from: pending)
        #expect(!editor.hasChanges)
        #expect(editor.save() == nil)
        editor.stateChanged()
        #expect(editor.generator == nil)
        let next = try await f.edit()
        next.openGenerator()
        let other = try #require(next.generator)
        f.model.selectedItemId = "two"
        f.model.selectedItemId = "one"
        #expect(!next.canUse(other))
        next.insert(UUID().uuidString, from: other)
        #expect(!next.hasChanges)
        #expect(next.save() == nil)
    }

    @Test
    func failedSaveRetainsTheDraftAndSuccessfulRetryPreservesMetadata() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = try await f.edit()
        let original = f.harness.engine.storedItems
        editor.draft.name = "Updated"
        f.harness.engine.storedItems = []
        let failed = try #require(editor.save())
        await failed.value
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        #expect(editor.draft.errorMessage != nil)
        #expect(editor.hasChanges)
        f.harness.engine.storedItems = original
        let retry = try #require(editor.save())
        await retry.value
        #expect(f.model.presentedEditorMode == nil)
        #expect(f.model.selectedItemId == "one")
        let updated = try #require(f.harness.engine.storedItems.first)
        #expect(updated.name == "Updated")
        let preserved = updated.fields == original[0].fields && updated.login?.uris == original[0].login?.uris
        #expect(preserved)
    }

    @Test
    func savesKeepUntouchedNoteBytesAndUnknownFieldsAfterRemovingANeighbor() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let opaque = [
            FfiVaultField(name: nil, fieldType: .other(code: 8), value: nil, linkedId: 21),
            FfiVaultField(name: "", fieldType: .other(code: 9), value: "", linkedId: nil),
            FfiVaultField(name: "  Name  ", fieldType: .other(code: 10), value: "", linkedId: nil),
        ]
        let neighbor = FfiVaultField(name: "Old", fieldType: .text, value: "Old", linkedId: nil)
        for source in [String?.none, "", "\t \r\n", "Cafe\u{301}\r\n"] {
            f.harness.engine.storedItems[0].notes = source
            f.harness.engine.storedItems[0].fields = [neighbor] + opaque
            try f.store.reloadItemsFromSharedStorage()
            let editor = try await f.edit()
            let removable = try #require(editor.draft.customFields.first)
            editor.draft.removeCustomField(id: removable.id)
            editor.draft.favorite.toggle()
            let write = try #require(editor.save())
            await write.value
            #expect(f.model.presentedEditorMode == nil)
            let updated = try #require(f.harness.engine.storedItems.first)
            let fieldsPreserved = updated.fields == opaque
            let unchanged = updated.notes?.utf8.elementsEqual((source ?? "").utf8) ?? (source == nil)
            #expect(fieldsPreserved)
            let sources = try #require(f.harness.engine.editedFieldSources)
            let expected: [UInt32?] = opaque.indices.map { UInt32($0 + 1) }
            #expect(sources == expected)
            #expect(unchanged)
            #expect((updated.notes == nil) == (source == nil))
        }
    }

    @Test
    func savingWebsitesTracksMovedDuplicatesEditsAndNewRowsAfterFiltering() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let duplicate = FfiVaultLoginUri(uri: "https://duplicate.example.test", matchType: nil)
        let empty = FfiVaultLoginUri(uri: nil, matchType: 2)
        f.harness.engine.storedItems[0].login?.uris = [duplicate, duplicate, duplicate, duplicate, empty]
        try f.store.reloadItemsFromSharedStorage()
        let editor = try await f.edit()
        let draft = editor.draft
        draft.removeLoginUri(id: draft.loginUris[0].id)
        draft.loginUris.swapAt(0, 1)
        draft.loginUris[2].uri = "https://changed.example.test"
        draft.loginUris.insert(EditableLoginUri(uri: duplicate.uri ?? ""), at: 1)
        draft.loginUris.insert(EditableLoginUri(), at: 0)
        let write = try #require(editor.save())
        await write.value
        #expect(f.model.presentedEditorMode == nil)
        let sources = try #require(f.harness.engine.editedUriSources)
        #expect(sources == [2, nil, 1, 3, 4])
        let uris = try #require(f.harness.engine.storedItems.first?.login?.uris)
        let preserved = uris.last == empty && uris.prefix(3).allSatisfy { $0 == duplicate }
        #expect(preserved)
    }

    @Test(arguments: [false, true])
    func returnAndCommandSShareValidationAndOneInFlightSave(lock: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        let invalid = try #require(editor.save())
        await invalid.value
        #expect(editor.draft.errorMessage != nil)
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        #expect(f.harness.engine.createdNewItems.isEmpty)
        editor.draft.name = "Valid"
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.harness.engine.holdNextEditorSnapshot(at: gate)
        let writing = try #require(editor.save())
        #expect(editor.save() == nil)
        try await gate.waitUntilEntered()
        #expect(editor.save() == nil)
        editor.requestDismissal()
        #expect(editor.confirmation == nil)
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        if lock {
            #expect(editor.accepts(.lock))
            await editor.lock()
            #expect(f.store.status == .locked)
            #expect(f.model.presentedEditorMode == nil)
            #expect(editor.draft.isClosed)
        }
        gate.open()
        await writing.value
        #expect(f.harness.engine.createdNewItems.count == 1)
        #expect(f.model.presentedEditorMode == nil)
        if lock {
            #expect(f.model.selectedItemId == "one")
        } else {
            #expect(f.model.selectedItemId != "one")
        }
    }

    @Test
    func aQueuedSaveCannotWriteAfterFocusLossOrDraftReplacement() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        editor.draft.name = "Draft"
        let queued = try #require(editor.save())
        f.focused = false
        await queued.value
        #expect(f.harness.engine.createdNewItems.isEmpty)
        f.focused = true
        let reselected = try #require(editor.save())
        f.model.selectedItemId = "two"
        f.model.selectedItemId = "one"
        await reselected.value
        #expect(f.harness.engine.createdNewItems.isEmpty)
        let another = try #require(editor.save())
        let replacement = f.open(.create(.login))
        await another.value
        #expect(f.harness.engine.createdNewItems.isEmpty)
        #expect(f.model.presentedEditorMode?.draft === replacement.draft)
    }

    @Test
    func aDetachedSheetCannotHandleCommandsForTheForegroundWindow() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let mode = ItemEditorMode.create(.login)
        f.model.presentedEditorMode = mode
        let editor = ItemEditorSession(store: f.store, model: f.model, mode: mode)
        editor.draft.name = "Inactive"
        #expect(editor.save() == nil)
        editor.openGenerator()
        editor.cancel()
        editor.addWebsite()
        editor.addField()
        await editor.lock()
        #expect(f.model.presentedEditorMode?.draft === mode.draft)
        #expect(editor.generator == nil)
        #expect(editor.confirmation == nil)
        #expect(editor.draft.loginUris.count == 1)
        #expect(editor.draft.customFields.isEmpty)
        #expect(f.store.status == .unlocked)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func theEditorLockCommandRetiresARequestedInsertionWithoutConfirmation() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        editor.draft.name = "Edited"
        editor.openGenerator()
        let pending = try #require(editor.generator)
        f.focused = false
        #expect(!editor.accepts(.lock))
        await editor.lock()
        #expect(f.store.status == .unlocked)
        f.focused = true
        #expect(editor.accepts(.lock))
        await editor.lock()
        #expect(f.store.status == .locked)
        #expect(editor.confirmation == nil)
        #expect(editor.draft.isClosed)
        editor.insert(UUID().uuidString, from: pending)
        #expect(editor.draft.loginPassword.isEmpty)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func aLateSaveAfterSelectionRoundTripDoesNotSilentlyInviteAnotherWrite() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = f.open(.create(.login))
        editor.draft.name = "Draft"
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.harness.engine.holdNextEditorSnapshot(at: gate)
        let write = try #require(editor.save())
        try await gate.waitUntilEntered()
        f.model.selectedItemId = "two"
        f.model.selectedItemId = "one"
        gate.open()
        await write.value
        #expect(f.harness.engine.createdNewItems.count == 1)
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        #expect(editor.draft.errorMessage != nil)
        #expect(f.model.selectedItemId == "one")
    }

    @Test
    func switchingStoresAtAnEqualEpochCannotRestoreOldSheetActions() async throws {
        let first = try await Fixture()
        defer { first.cleanup() }
        let second = try await Fixture()
        defer { second.cleanup() }
        let editor = first.open(.create(.login))
        editor.draft.name = "Draft"
        editor.openGenerator()
        let request = try #require(editor.generator)
        #expect(first.store.sessionEpoch == second.store.sessionEpoch)
        let mode = try #require(first.model.presentedEditorMode)
        let switched = ItemEditorSession(store: second.store, model: first.model, mode: mode) { _ in true }
        #expect(switched.draftState == .expired)
        #expect(!editor.canUse(request))
        #expect(editor.save() == nil)
        #expect(switched.save() == nil)
        switched.stateChanged()
        #expect(first.model.presentedEditorMode == nil)
        #expect(first.harness.engine.createdNewItems.isEmpty)
        #expect(second.harness.engine.createdNewItems.isEmpty)
    }

    @Test
    func lockingRetiresBothThePromptAndItsOriginalDraft() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = try await f.edit()
        editor.draft.notes = "Edited"
        editor.cancel()
        let pending = try #require(editor.confirmation)
        try await f.store.lock()
        editor.stateChanged()
        #expect(editor.confirmation == nil)
        #expect(editor.draft.isClosed)
        #expect(f.model.presentedEditorMode == nil)
        try await f.store.unlockWithPassword(f.harness.engine.expectedMasterPassword)
        let next = f.open(.create(.login))
        editor.discard(pending)
        #expect(f.model.presentedEditorMode?.draft === next.draft)
        #expect(f.harness.engine.createdNewItems.isEmpty)
    }
}
