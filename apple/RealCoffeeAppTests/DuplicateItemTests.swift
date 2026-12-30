import AppKit
import Carbon
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct DuplicateItemTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let state = VaultMenuState()
        var focused = true
        var store: VaultStore { harness.store }
        var engine: TestVaultEngine { harness.engine }

        var menu: VaultMenuContext {
            VaultMenuContext(store: store, model: model, state: state) { [weak self] in
                self?.focused == true
            }
        }

        init(_ item: FfiVaultItem) async throws {
            engine.storedItems = [item, TestFixtures.login(id: "other", name: "Other")]
            engine.storedFolders = [FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil)]
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid",
                email: "duplicate@example.invalid",
                masterPassword: engine.expectedMasterPassword
            )
            model.selectedItemId = item.id
        }

        func approve() async throws {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = engine.expectedMasterPassword
            let approved = await model.submitRepromptPassword(for: item, store: store)
            try #require(approved)
        }

        func editor() throws -> ItemEditorSession {
            let mode = try #require(model.presentedEditorMode)
            return ItemEditorSession(store: store, model: model, mode: mode) { [weak self] _ in
                self?.focused == true
            }
        }

        func duplicate() throws -> ItemEditorSession {
            let target = try #require(menu.target(id: model.selectedItemId))
            menu.perform(.duplicate, on: target)
            return try editor()
        }

        func cleanup() {
            model.presentedEditorMode = nil
            harness.cleanup()
        }
    }

    private func login(protected: Bool = false) -> FfiVaultItem {
        var item = TestFixtures.login(
            id: "one", name: "First", password: UUID().uuidString, uri: "https://example.invalid",
            folderId: "work", favorite: true, notes: "\t\r\n",
            fields: [
                FfiVaultField(name: "  Field  ", fieldType: .hidden, value: UUID().uuidString, linkedId: nil),
                FfiVaultField(name: nil, fieldType: .text, value: "", linkedId: nil),
                FfiVaultField(name: "Enabled", fieldType: .boolean, value: "true", linkedId: nil),
            ]
        )
        item.reprompt = protected ? 1 : nil
        item.revisionDate = "2025-03-01T00:00:00Z"
        item.creationDate = "2024-03-01T00:00:00Z"
        item.login?.uris[0].matchType = 3
        item.login?.passwordRevisionDate = item.revisionDate
        item.passwordHistory = [FfiVaultPasswordHistory(password: UUID().uuidString, lastUsedDate: nil)]
        return item
    }

    private func key(repeating: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "d", charactersIgnoringModifiers: "d",
            isARepeat: repeating, keyCode: UInt16(kVK_ANSI_D)
        ))
    }

    @Test
    func duplicateFollowsTheClickedRowAndCancelOnlyDiscardsEdits() async throws {
        let source = login()
        let f = try await Fixture(source)
        defer { f.cleanup() }
        #expect(VaultItemActions.duplicateShortcut.key == "d")
        #expect(VaultItemActions.duplicateShortcut.modifiers == .command)
        f.model.selectedItemId = "other"
        #expect(f.menu.rowTarget(for: [source.id, "other"]) == nil)
        let clicked = try #require(f.menu.rowTarget(for: [source.id]))
        f.menu.perform(.duplicate, on: clicked, event: try key())
        #expect(f.model.presentedEditorMode == nil)
        f.focused = false
        f.menu.perform(.duplicate, on: clicked)
        #expect(f.model.presentedEditorMode == nil)
        f.focused = true
        f.menu.perform(.duplicate, on: clicked)
        let editor = try f.editor()
        #expect(f.model.selectedItemId == source.id)
        #expect(!editor.draft.isEditing)
        #expect(editor.draft.isDuplicate)
        #expect(!editor.hasChanges)
        #expect(editor.draft.folderId == "work")
        #expect(editor.draft.favorite)
        let seeded = editor.draft.name == source.name && editor.draft.loginPassword == source.login?.password
        #expect(seeded)
        editor.draft.name = "Changed"
        editor.cancel()
        let prompt = try #require(editor.confirmation)
        editor.keepEditing(prompt)
        editor.draft.name = source.name
        #expect(!editor.hasChanges)
        editor.cancel()
        #expect(f.model.presentedEditorMode == nil)
        #expect(editor.draft.isClosed)
        #expect(editor.save() == nil)
        let unchanged = f.engine.storedItems.first == source
        #expect(unchanged)
        #expect(f.engine.createdNewItems.isEmpty)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func commandDLeavesNativeTextEditingAndSelectedTextAlone() async throws {
        let f = try await Fixture(login())
        defer { f.cleanup() }
        let target = try #require(f.menu.target(id: "one"))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 280, height: 140), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(f.state.marker)
        let text = NSTextView(frame: content.bounds)
        text.string = "Example"
        content.addSubview(text)
        try #require(window.makeFirstResponder(text))
        f.menu.perform(.duplicate, on: target, event: try key())
        #expect(f.model.presentedEditorMode == nil)
        text.isEditable = false
        text.isSelectable = true
        text.setSelectedRange(NSRange(location: 0, length: 3))
        f.menu.perform(.duplicate, on: target, event: try key())
        #expect(f.model.presentedEditorMode == nil)
        #expect(text.selectedRange().length == 3)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func aCancelledDuplicateRequiresAFreshMenuActionAndTheOriginalModel() async throws {
        let f = try await Fixture(login())
        defer { f.cleanup() }
        let target = try #require(f.menu.target(id: "one"))
        let editor = try f.duplicate()
        let another = VaultSplitViewModel()
        another.selectedItemId = "one"
        let unrelated = try #require(VaultDetailAccess(store: f.store, model: another, id: "one"))
        #expect(unrelated.target == editor.access?.target)
        #expect(editor.draft.state(for: unrelated, in: f.store) == .expired)
        let completed = await editor.draft.saveIfCurrent(access: unrelated, store: f.store) != nil
        #expect(!completed)
        editor.cancel()
        f.menu.perform(.duplicate, on: target)
        #expect(f.model.presentedEditorMode == nil)
        let next = try f.duplicate()
        #expect(next.draft !== editor.draft)
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.isEmpty)
    }

    @Test
    func protectedDuplicateRetriesAndCreatesOnceWithoutHistoryOrInheritedApproval() async throws {
        let source = login(protected: true)
        let f = try await Fixture(source)
        defer { f.cleanup() }
        let denied = try #require(f.menu.target(id: source.id))
        #expect(!denied.permits(.duplicate))
        f.menu.perform(.duplicate, on: denied)
        #expect(f.model.presentedEditorMode == nil)
        try await f.approve()
        f.menu.perform(.duplicate, on: denied)
        #expect(f.model.presentedEditorMode == nil)
        let target = try #require(f.menu.target(id: source.id))
        #expect(target.permits(.duplicate))
        f.menu.perform(.duplicate, on: target, event: try key(repeating: true))
        #expect(f.model.presentedEditorMode == nil)
        f.menu.perform(.duplicate, on: target, event: try key())
        let editor = try f.editor()
        let draft = editor.draft
        #expect(draft.reprompt)
        draft.reprompt = false
        #expect(editor.save() == nil)
        draft.reprompt = true
        draft.cipherType = .secureNote
        #expect(editor.save() == nil)
        draft.cipherType = .login
        draft.name = "New login"
        f.menu.perform(.duplicate, on: target)
        #expect(f.model.presentedEditorMode?.draft === draft)
        #expect(f.engine.createdNewItems.isEmpty)
        draft.customFields.append(EditableCustomField(name: ApiCredentialPresentation.markerFieldName))
        let failure = try #require(editor.save())
        await failure.value
        #expect(draft.errorMessage != nil)
        #expect(draft.canSave)
        #expect(draft.name == "New login")
        #expect(f.model.presentedEditorMode?.draft === draft)
        #expect(f.engine.createdNewItems.isEmpty)
        draft.customFields.removeLast()
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let saving = try #require(editor.save())
        #expect(editor.save() == nil)
        try await gate.waitUntilEntered()
        #expect(editor.save() == nil)
        gate.open()
        await saving.value
        #expect(f.model.presentedEditorMode == nil)
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.count == 1)
        let created = try #require(f.model.selectedItem(in: f.store))
        #expect(created.id != source.id)
        #expect(created.name == "New login")
        #expect(created.reprompt == 1)
        let inheritedApproval = f.model.isRevealed(created, store: f.store)
        #expect(!inheritedApproval)
        #expect(created.folderId == source.folderId)
        #expect(created.favorite)
        #expect(created.login?.passwordRevisionDate == nil)
        #expect(created.passwordHistory.isEmpty)
        #expect(created.login?.fido2Credentials.isEmpty == true)
        #expect(created.creationDate != source.creationDate)
        #expect(created.revisionDate != source.revisionDate)
        var expected = source.login
        expected?.passwordRevisionDate = nil
        let preserved = created.login == expected && created.fields == source.fields
            && created.notes == source.notes && f.engine.storedItems.first == source
        #expect(preserved)
    }

    @Test(arguments: [false, true])
    func engineLockOrSignOutRetiresTheDuplicateAndItsApproval(_ signedOut: Bool) async throws {
        let f = try await Fixture(login(protected: true))
        defer { f.cleanup() }
        try await f.approve()
        let editor = try f.duplicate()
        f.engine.currentStatus = signedOut ? .signedOut : .locked
        let failure = try #require(editor.save())
        await failure.value
        f.engine.currentStatus = .unlocked
        #expect(editor.draft.isClosed)
        #expect(!editor.draftState.showsDraft)
        #expect(f.model.presentedEditorMode == nil)
        #expect(f.menu.target(id: "one")?.authorized == false)
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.isEmpty)
    }

    @Test(arguments: [false, true])
    func thrownErrorsAfterCreationRequireSyncAndNeverResubmit(_ snapshotFailed: Bool) async throws {
        let source = login(protected: true)
        let f = try await Fixture(source)
        defer { f.cleanup() }
        try await f.approve()
        let editor = try f.duplicate()
        let detail = UUID().uuidString
        if snapshotFailed {
            f.engine.nextEditorSnapshotFailure = .Storage(message: detail)
        } else {
            f.engine.nextCreateResponseFailure = .Network(message: detail)
        }
        editor.draft.name = "New login"
        let writing = try #require(editor.save())
        await writing.value
        #expect(f.engine.createdNewItems.count == 1)
        #expect(f.engine.storedItems.count == 3)
        #expect(f.store.items.count == 2)
        #expect(f.model.selectedItemId == source.id)
        #expect(f.model.presentedEditorMode?.draft === editor.draft)
        #expect(editor.draftState == .current)
        let message = try #require(editor.draft.errorMessage)
        let safePrompt = message.contains("sync the vault") && !message.contains(detail)
        #expect(safePrompt)
        #expect(!editor.draft.canSave)
        #expect(editor.save() == nil)
        editor.draft.name = ""
        let retry = await editor.draft.saveIfCurrent(access: editor.access, store: f.store) != nil
        #expect(!retry)
        let promptPreserved = editor.draft.errorMessage == message
        #expect(promptPreserved)
        editor.draft.name = "Changed"
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.store.items.count == 3)
        #expect(editor.save() == nil)
        let resubmitted = await editor.draft.saveIfCurrent(access: editor.access, store: f.store) != nil
        #expect(!resubmitted)
        #expect(f.engine.createdNewItems.count == 1)
        let originalIntact = f.engine.storedItems.first == source
        #expect(originalIntact)
    }

    @Test
    func unconfirmedDeliveryCannotSubmitAnotherCopy() async throws {
        let f = try await Fixture(login())
        defer { f.cleanup() }
        let editor = try f.duplicate()
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let writing = try #require(editor.save())
        try await gate.waitUntilEntered()
        try #require(f.engine.storedItems.count == 3)
        f.engine.storedItems[2].name = "Newer"
        try f.store.reloadItemsFromSharedStorage()
        gate.open()
        await writing.value
        #expect(editor.draftState == .current)
        #expect(editor.draft.errorMessage?.contains("sync the vault") == true)
        #expect(f.model.selectedItemId == "one")
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.count == 1)
    }

    @Test
    func aReturnedSourceIDCannotConfirmOrRepeatACreate() async throws {
        var source = login()
        source.id = "item-101"
        let f = try await Fixture(source)
        defer { f.cleanup() }
        f.engine.nextItemNumber = 100
        let editor = try f.duplicate()
        editor.draft.name = "Copy"
        var callbacks = 0
        let completed = await editor.draft.saveIfCurrent(
            access: editor.access,
            store: f.store,
            onSaved: { _ in callbacks += 1 },
            dismiss: { callbacks += 1 }
        ) != nil
        #expect(!completed)
        #expect(callbacks == 0)
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.count == 1)
        let originalIntact = f.engine.storedItems.first == source
        #expect(originalIntact)
    }

    @Test
    func supportedPersonalItemsKeepTheirTypedPayloadAndCustomFields() async throws {
        let marker = FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)
        let extra = FfiVaultField(name: "Extra", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        let expiry = FfiVaultField(name: "EXPIRES", fieldType: .text, value: "2031-05-02", linkedId: nil)
        var identity = TestFixtures.identity(id: "one", name: "Identity")
        identity.identity?.middleName = "  "
        let sources = [
            identity,
            TestFixtures.card(id: "one", name: "Card", brand: "Issuer"),
            TestFixtures.secureNote(id: "one", name: "Note", notes: "Cafe\u{301}\r\n", fields: [extra]),
            TestFixtures.secureNote(id: "one", name: "Note", notes: nil),
            TestFixtures.secureNote(id: "one", name: "Note", notes: ""),
            TestFixtures.login(
                id: "one", name: "API", fields: [extra, marker, expiry],
                isApiCredential: true, apiCredentialExpiry: expiry.value
            ),
        ]
        for source in sources {
            let f = try await Fixture(source)
            defer { f.cleanup() }
            let editor = try f.duplicate()
            #expect(!editor.hasChanges)
            editor.draft.folderId = "work"
            let saving = try #require(editor.save())
            await saving.value
            let created = try #require(f.model.selectedItem(in: f.store))
            #expect(created.id != source.id)
            #expect(created.folderId == "work")
            let preserved = created.card == source.card && created.identity == source.identity
                && created.secureNote == source.secureNote && created.notes == source.notes
                && created.fields == source.fields && created.login == source.login
                && created.apiCredentialExpiry == source.apiCredentialExpiry
                && created.isApiCredential == source.isApiCredential && f.engine.storedItems.first == source
            #expect(preserved)
        }
    }

    @Test
    func reorderedDuplicateFieldsAndURIsCreateOnceWithoutRewritingTheSource() async throws {
        let marker = FfiVaultField(
            name: ApiCredentialPresentation.markerFieldName, fieldType: .text,
            value: apiCredentialMarkerValue(), linkedId: nil
        )
        let expires = FfiVaultField(
            name: ApiCredentialPresentation.expiresFieldName.uppercased(), fieldType: .text,
            value: ItemEditorViewModel.expiryString(from: .now), linkedId: nil
        )
        let removed = FfiVaultField(name: UUID().uuidString, fieldType: .text, value: nil, linkedId: nil)
        let empty = FfiVaultField(name: nil, fieldType: .text, value: "", linkedId: nil)
        let retained = FfiVaultField(
            name: " \(UUID()) ", fieldType: .hidden, value: UUID().uuidString, linkedId: nil
        )
        var source = TestFixtures.login(
            id: UUID().uuidString, name: UUID().uuidString, password: UUID().uuidString,
            fields: [removed, marker, empty, expires, retained], isApiCredential: true,
            apiCredentialExpiry: expires.value
        )
        let padded = FfiVaultLoginUri(uri: " https://\(UUID()).invalid ", matchType: 3)
        var moved = FfiVaultLoginUri(uri: "https://\(UUID()).invalid", matchType: 2)
        source.login?.uris = [FfiVaultLoginUri(uri: "https://\(UUID()).invalid", matchType: nil), padded, moved]
        source.reprompt = 1
        let f = try await Fixture(source)
        defer { f.cleanup() }
        try await f.approve()
        let editor = try f.duplicate()
        let draft = editor.draft
        try #require(draft.customFields.count == 3)
        try #require(draft.loginUris.count == 3)
        draft.customFields.removeFirst()
        draft.customFields.swapAt(0, 1)
        draft.customFields.insert(EditableCustomField(), at: 1)
        draft.loginUris.removeFirst()
        draft.loginUris.swapAt(0, 1)
        draft.loginUris[0].matchType = 5
        draft.loginUris.insert(EditableLoginUri(), at: 1)
        let saving = try #require(editor.save())
        await saving.value
        #expect(f.engine.createdNewItems.count == 1)
        let saved = try #require(f.model.selectedItem(in: f.store))
        #expect(saved.id != source.id)
        moved.matchType = 5
        let fieldsMatch = saved.fields == [retained, marker, empty, expires]
        let urisMatch = saved.login?.uris == [moved, padded]
        let sourceIntact = f.engine.storedItems.first == source
        #expect(fieldsMatch)
        #expect(urisMatch)
        #expect(sourceIntact)
    }

    @Test
    func protectedEnvironmentCopiesPreserveEditedSourceWithoutPublishingASummary() async throws {
        let original = "MODE=original\r\n"
        let updated = "\u{FEFF}# sample\r\nMODE='Cafe\u{301}'   \r\n"
        for body in [updated, " \t\r\n", ""] {
            var source = TestFixtures.secureNote(id: "one", name: "Configuration", notes: original)
            source.reprompt = 1
            let f = try await Fixture(source)
            defer { f.cleanup() }
            f.menu.go(to: .environments)
            #expect(f.model.selectedSection == .environments)
            #expect(f.model.filteredItems(in: f.store).map(\.id) == [source.id])
            f.model.selectedItemId = source.id
            #expect(f.menu.target(id: source.id)?.permits(.duplicate) == false)
            try await f.approve()
            let editor = try f.duplicate()
            editor.draft.notes = body
            editor.cancel()
            let prompt = try #require(editor.confirmation)
            editor.keepEditing(prompt)
            let retained = editor.draft.notes.utf8.elementsEqual(body.utf8)
            #expect(retained)
            #expect(f.engine.createdNewItems.isEmpty)
            let writing = try #require(editor.save())
            await writing.value
            #expect(f.model.presentedEditorMode == nil)
            #expect(editor.draft.notes.isEmpty)
            #expect(f.engine.createdNewItems.count == 1)
            let saved = try #require(f.engine.storedItems.last)
            #expect(saved.id != source.id)
            #expect(saved.reprompt == 1)
            let exact = saved.notes?.utf8.elementsEqual(body.utf8) == true && f.engine.storedItems.first == source
            #expect(exact)
            #expect(f.store.publishedNoteSubtitle(for: saved.id) == nil)
            let isEnvironment = body == updated
            #expect(f.model.selectedItemId == (isEnvironment ? saved.id : nil))
            #expect(f.model.count(for: .environments, in: f.store) == (isEnvironment ? 2 : 1))
        }
    }

    @Test
    func unsafeOrAmbiguousSourcesAreDisabledBeforeDispatch() async throws {
        let f = try await Fixture(login())
        defer { f.cleanup() }
        var registration = login()
        registration.login?.fido2Credentials = [FfiVaultFido2Credential(
            credentialId: UUID().uuidString, keyType: nil, keyAlgorithm: nil, keyCurve: nil,
            keyValue: UUID().uuidString, rpId: "example.invalid", userHandle: nil, userName: nil,
            counter: nil, rpName: nil, userDisplayName: nil, discoverable: nil, creationDate: nil
        )]
        var unsupported = login()
        unsupported.cipherType = .other(code: 9)
        var ambiguous = login()
        ambiguous.card = TestFixtures.card(id: "card", name: "Card").card
        var shared = login()
        shared.organizationId = "organization"
        var collection = login()
        collection.collectionIds = ["collection"]
        var missingFolder = login()
        missingFolder.folderId = "gone"
        var unknownNote = TestFixtures.secureNote(id: "one", name: "Note", notes: nil)
        unknownNote.secureNote?.noteType = 4
        var unknownMatch = login()
        unknownMatch.login?.uris[0].matchType = 255
        var unknownProtection = login()
        unknownProtection.reprompt = 2
        let marker = FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)
        let secret = FfiVaultField(name: "Expires", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        let unknown = FfiVaultField(name: "Future", fieldType: .other(code: 9), value: UUID().uuidString, linkedId: nil)
        let linked = FfiVaultField(name: "Linked", fieldType: .linked, value: nil, linkedId: 100)
        let linkedText = FfiVaultField(name: "Linked", fieldType: .text, value: nil, linkedId: 100)
        let malformed = FfiVaultField(name: "Expires", fieldType: .text, value: "soon", linkedId: nil)
        let sources: [FfiVaultItem] = [
            registration, unsupported, ambiguous, shared, collection, missingFolder, unknownNote,
            unknownMatch, unknownProtection, TestFixtures.sshKey(id: "one", name: "SSH"),
            TestFixtures.login(id: "one", name: "OTP", totp: UUID().uuidString),
            TestFixtures.login(id: "one", name: "Unknown", fields: [unknown]),
            TestFixtures.login(id: "one", name: "Linked", fields: [linked]),
            TestFixtures.login(id: "one", name: "Linked text", fields: [linkedText]),
            TestFixtures.login(id: "one", name: "API", fields: [marker, malformed], isApiCredential: true),
            TestFixtures.login(id: "one", name: "API", fields: [marker, marker], isApiCredential: true),
            TestFixtures.login(id: "one", name: "API", fields: [marker, secret], isApiCredential: true),
            TestFixtures.login(id: "one", name: "Trash", deletedDate: "2026-03-01T00:00:00Z"),
        ]
        for source in sources {
            f.engine.storedItems = [source]
            try f.store.reloadItemsFromSharedStorage()
            f.model.selectedSection = source.deletedDate == nil ? .allItems : .trash
            if source.reprompt != nil { try await f.approve() }
            let target = try #require(f.menu.target(id: source.id))
            #expect(!target.permits(.duplicate))
            f.menu.perform(.duplicate, on: target)
            #expect(f.model.presentedEditorMode == nil)
            let unchanged = f.engine.storedItems.first == source
            #expect(unchanged)
        }
        #expect(f.engine.createdNewItems.isEmpty)
        #expect(f.engine.sshPrivateKeyCallCount == 0)
    }

    enum Interruption: CaseIterable, Sendable {
        case selection, navigation, search, filter, revoke, store, lock, signOut
        case sameID, recreation, trash, protection, favorite, folder
    }

    private func interrupt(_ interruption: Interruption, _ f: Fixture) async throws {
        let original = f.engine.storedItems
        switch interruption {
        case .selection:
            f.model.selectedItemId = "other"
            f.model.selectedItemId = original[0].id
            return
        case .navigation:
            f.model.selectedSection = .cards
            f.model.selectedSection = .allItems
            return
        case .search:
            f.model.searchQuery = "Other"
            f.model.searchQuery = ""
            return
        case .filter:
            f.model.selectedFolderId = "different"
            f.model.selectedFolderId = nil
            return
        case .revoke:
            f.model.endDetailReveal()
            return
        case .store:
            let replacement = try await Fixture(original[0])
            defer { replacement.cleanup() }
            #expect(f.store.sessionEpoch == replacement.store.sessionEpoch)
            _ = f.model.selectedItem(in: replacement.store)
            _ = f.model.selectedItem(in: f.store)
            return
        case .lock:
            try await f.store.lock()
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
            return
        case .signOut:
            let folders = f.engine.storedFolders
            try await f.store.signOut()
            f.engine.storedItems = [original[0]]
            f.engine.storedFolders = folders
            _ = try await f.store.signIn(
                baseUrl: "https://vault.invalid", email: "another@example.invalid",
                masterPassword: f.engine.expectedMasterPassword
            )
            return
        case .sameID: f.engine.storedItems[0].login?.password = UUID().uuidString
        case .recreation: f.engine.storedItems.removeFirst()
        case .trash: f.engine.storedItems[0].deletedDate = "2026-03-01T00:00:00Z"
        case .protection: f.engine.storedItems[0].reprompt = nil
        case .favorite: f.engine.storedItems[0].favorite.toggle()
        case .folder: f.engine.storedItems[0].folderId = nil
        }
        try f.store.reloadItemsFromSharedStorage()
        f.engine.storedItems = original
        try f.store.reloadItemsFromSharedStorage()
    }

    @Test(arguments: Interruption.allCases)
    func returningToTheSameItemCannotRestoreActionsOrDrafts(_ interruption: Interruption) async throws {
        let f = try await Fixture(login(protected: true))
        defer { f.cleanup() }
        try await f.approve()
        let old = try #require(f.menu.target(id: "one"))
        let editor = try f.duplicate()
        editor.openGenerator()
        let request = try #require(editor.generator)
        try await interrupt(interruption, f)
        switch interruption {
        case .favorite, .folder, .navigation, .search, .filter:
            #expect(f.menu.target(id: "one")?.authorized == true)
        default:
            #expect(f.menu.target(id: "one")?.authorized == false)
            try await f.approve()
        }
        #expect(!old.isCurrent(in: f.store, model: f.model))
        #expect(!editor.draftState.showsDraft)
        #expect(!editor.canUse(request))
        #expect(editor.save() == nil)
        let bypass = await editor.draft.save(store: f.store) != nil
        #expect(!bypass)
        editor.stateChanged()
        #expect(f.model.presentedEditorMode == nil)
        f.menu.perform(.duplicate, on: old)
        #expect(f.model.presentedEditorMode == nil)
        let fresh = try f.duplicate()
        #expect(fresh.draftState == .current)
        #expect(fresh.draft !== editor.draft)
        #expect(f.engine.createdNewItems.isEmpty)
    }

    @Test
    func queuedSaveRechecksSourceButUnrelatedUpdatesKeepTheDraft() async throws {
        let f = try await Fixture(login(protected: true))
        defer { f.cleanup() }
        try await f.approve()
        let editor = try f.duplicate()
        f.engine.storedItems[1].name = "Unrelated"
        try f.store.reloadItemsFromSharedStorage()
        #expect(editor.draftState == .current)
        let queued = try #require(editor.save())
        f.engine.storedItems[0].login?.password = UUID().uuidString
        try f.store.reloadItemsFromSharedStorage()
        await queued.value
        #expect(!editor.draftState.showsDraft)
        #expect(f.engine.createdNewItems.isEmpty)
    }

    @Test(arguments: [Interruption.selection, .lock, .sameID, .signOut])
    func deliveredCreateDoesNotSelectItsResultAfterInterruption(_ interruption: Interruption) async throws {
        let f = try await Fixture(login(protected: true))
        defer { f.cleanup() }
        try await f.approve()
        let editor = try f.duplicate()
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let writing = try #require(editor.save())
        try await gate.waitUntilEntered()
        try await interrupt(interruption, f)
        gate.open()
        await writing.value
        #expect(f.model.selectedItemId == "one")
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.count == 1)
        #expect(!editor.draftState.showsDraft)
    }
}
