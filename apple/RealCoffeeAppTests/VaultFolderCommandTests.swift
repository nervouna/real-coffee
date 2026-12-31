import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultFolderCommandTests {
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

        init() async throws {
            engine.storedFolders = [
                FfiVaultFolder(id: "a", name: "Work", creationDate: nil, revisionDate: nil),
                FfiVaultFolder(id: "b", name: "Work", creationDate: nil, revisionDate: nil),
                FfiVaultFolder(id: "empty", name: "Empty", creationDate: nil, revisionDate: nil),
            ]
            var protected = TestFixtures.login(id: "one", name: "First", password: UUID().uuidString, folderId: "a")
            protected.reprompt = 1
            engine.storedItems = [
                protected,
                TestFixtures.login(id: "two", name: "Second", folderId: "b"),
                TestFixtures.login(id: "other", name: "Other"),
                TestFixtures.login(id: "trash", name: "Discarded", folderId: "a", deletedDate: "2026-12-01"),
            ]
            try await signIn()
        }

        func signIn(email: String = "folders@example.invalid") async throws {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: email, masterPassword: engine.expectedMasterPassword
            )
        }

        func folder(_ id: String) throws -> VaultFolderTarget {
            try #require(menu.folderTarget(for: [.folder(id: id)]))
        }

        func deletion(_ id: String) throws -> VaultMenuPrompt {
            menu.requestFolderDeletion(try folder(id))
            return try #require(state.pending)
        }

        func approve() async throws {
            model.selectedItemId = "one"
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = engine.expectedMasterPassword
            let approved = await model.submitRepromptPassword(for: item, store: store)
            try #require(approved)
        }

        func edit(_ id: String) throws -> ItemEditorSession {
            model.selectedItemId = id
            menu.perform(.edit, on: try #require(menu.target(id: id)))
            let mode = try #require(model.presentedEditorMode)
            return ItemEditorSession(store: store, model: model, mode: mode) { _ in true }
        }

        func cleanup() {
            model.presentedEditorMode = nil
            harness.cleanup()
        }
    }

    @Test
    func onlyCurrentUserFolderRowsOfferCommandsAndReturnRequiresSidebarFocus() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        let sections = VaultDestination.categories.map(\.id) + [.watchtower, .trash, .folder(id: "missing")]
        f.model.selectedFolderId = "a"
        for section in sections {
            f.model.selectedSection = section
            #expect(menu.selectedFolder == nil)
            #expect(menu.folderTarget(for: [section]) == nil)
            #expect(!menu.renameFocusedFolder(sidebarFocused: true, modifiers: []))
        }
        f.model.selectedFolderId = nil
        #expect(menu.folderTarget(for: []) == nil)
        #expect(menu.folderTarget(for: [.folder(id: "a"), .folder(id: "b")]) == nil)
        f.model.selectedSection = .folder(id: "a")
        #expect(!menu.renameFocusedFolder(sidebarFocused: false, modifiers: []))
        #expect(!menu.renameFocusedFolder(sidebarFocused: true, modifiers: [.command]))
        f.focused = false
        #expect(!menu.renameFocusedFolder(sidebarFocused: true, modifiers: []))
        f.focused = true
        #expect(menu.renameFocusedFolder(sidebarFocused: true, modifiers: []))
        let form = try #require(menu.folderForm)
        #expect(form.initialName == "Work")
        #expect(!menu.renameFocusedFolder(sidebarFocused: true, modifiers: []))
        menu.cancel(form)
        #expect(!f.model.isNewFolderSheetPresented)
        #expect(f.model.selectedSection == .folder(id: "a"))
    }

    @Test
    func clickedFolderAndVaultRenameUseDistinctIDsAndRejectStaleSheets() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.model.selectedSection = .folder(id: "a")
        f.model.selectedItemId = "one"
        let choices = f.store.folderChoices
        try #require(choices.count == 3)
        #expect(choices[0].title != choices[1].title)
        menu.renameFolder(try f.folder("b"))
        let first = try #require(menu.folderForm)
        #expect(menu.submit(first, name: " \n  ") == nil)
        #expect(menu.submit(first, name: " Work ") == nil)
        menu.cancel(first)
        menu.renameFolder(try f.folder("b"))
        let clicked = try #require(menu.folderForm)
        menu.cancel(first)
        #expect(menu.submit(first, name: "Wrong") == nil)
        let rename = try #require(menu.submit(clicked, name: "  Archive \n"))
        #expect(menu.submit(clicked, name: "Repeated") == nil)
        await rename.value
        #expect(f.store.folders.map(\.name) == ["Work", "Archive", "Empty"])
        #expect(f.model.selectedSection == .folder(id: "a"))
        #expect(f.model.selectedItemId == "one")
        let selected = try #require(menu.selectedFolder)
        menu.renameFolder(selected)
        let form = try #require(menu.folderForm)
        await menu.submit(form, name: "Archive")?.value
        #expect(f.store.folders.map(\.name) == ["Archive", "Archive", "Empty"])
        #expect(f.store.folders.map(\.id) == ["a", "b", "empty"])
        #expect(f.model.selectedSection == .folder(id: "a"))
        menu.renameFolder(selected)
        #expect(menu.folderForm == nil)
    }

    @Test
    func literalSuffixesCannotCollideWithGeneratedFolderTitlesAfterReordering() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedFolders[2].name = "Work (1)"
        _ = try await f.store.sync()
        let choices = f.store.folderChoices
        let titles = Dictionary(uniqueKeysWithValues: choices.map { ($0.id, $0.title) })
        #expect(Set(titles.values).count == 3)
        #expect(titles["empty"] == "Work (1)")
        f.engine.storedFolders.reverse()
        _ = try await f.store.sync()
        #expect(f.menu.folderDestinations.map(\.choice) == Array(choices.reversed()))
        for choice in choices {
            let prompt = try f.deletion(choice.id)
            #expect(f.menu.title(for: prompt) == "Delete folder \"\(choice.title)\"?")
            f.menu.cancel(prompt)
        }
    }

    @Test
    func deletionCountsTrashKeepsEveryItemAndRetiresStaleDetailActions() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.model.selectedSection = .folder(id: "a")
        try await f.approve()
        let old = try #require(menu.target(id: "one"))
        let before = f.store.repromptVersion(for: old.id)
        let gate = TrashMoveGate()
        gate.open()
        f.engine.trashMoveGate = gate
        var expected = f.engine.storedItems
        expected[0].folderId = nil
        expected[3].folderId = nil
        let canceled = try f.deletion("a")
        #expect(canceled.command == "Delete Folder")
        #expect(canceled.message.contains("2 items"))
        #expect(canceled.message.contains("kept"))
        menu.cancel(canceled)
        #expect(menu.confirm(canceled) == nil)
        #expect(f.engine.storedFolders.count == 3)
        let prompt = try f.deletion("a")
        f.engine.storedItems[2].favorite.toggle()
        expected[2].favorite.toggle()
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.state.pending == prompt)
        let task = try #require(menu.confirm(prompt))
        #expect(menu.confirm(prompt) == nil)
        await task.value
        #expect(gate.enteredCount == 0)
        let preserved = expected == f.engine.storedItems
        #expect(preserved)
        #expect(f.store.items.map(\.id) == ["one", "two", "other"])
        #expect(f.store.deletedItems.map(\.id) == ["trash"])
        #expect(f.store.folderChoices.map(\.id) == ["b", "empty"])
        #expect(f.model.selectedSection == .allItems)
        #expect(f.model.selectedItemId == "one")
        #expect(f.store.repromptVersion(for: old.id) == before)
        #expect(!menu.copy(.password, on: old))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
        #expect(menu.target(id: "one")?.authorized == true)
        let empty = try f.deletion("empty")
        #expect(empty.message.contains("0 items"))
        await menu.confirm(empty)?.value
        #expect(f.store.folders.map(\.id) == ["b"])
        #expect(gate.enteredCount == 0)
    }

    @Test
    func deletingAFolderKeepsOpaqueFieldsWithoutAssumingApprovalSurvives() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let opaque = FfiVaultField(name: "Opaque", fieldType: .other(code: 8), value: nil, linkedId: 21)
        f.engine.storedItems[0].fields = [opaque]
        try f.store.reloadItemsFromSharedStorage()
        try await f.approve()
        let old = try #require(f.menu.target(id: "one"))
        #expect(old.authorized)
        let pending = try f.deletion("a")
        let task = try #require(f.menu.confirm(pending))
        await task.value
        let retained = try #require(f.store.publishedItem(for: old.id))
        let preserved = retained.fields == [opaque] && retained.folderId == nil
        #expect(preserved)
        #expect(f.menu.target(id: old.id)?.authorized == false)
        #expect(!f.menu.copy(.password, on: old))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func deletionCountsAndDetachesUnreadableLiveAndTrashedMembers() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.unreadableItemIDs = ["one", "trash"]
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.store.itemVersion(for: "one") == nil)
        #expect(f.store.deletedItems.isEmpty)
        f.engine.folderMembershipUnavailable = true
        f.menu.requestFolderDeletion(try f.folder("a"))
        #expect(f.state.pending == nil)
        f.engine.folderMembershipUnavailable = false
        let prompt = try f.deletion("a")
        #expect(prompt.message.contains("2 items"))
        #expect(prompt.message.contains("kept"))
        var expected = f.engine.storedItems
        expected[0].folderId = nil
        expected[3].folderId = nil
        let task = try #require(f.menu.confirm(prompt))
        await task.value
        #expect(f.store.folderChoice(id: "a") == nil)
        let preserved = f.engine.storedItems == expected
        #expect(preserved)
    }

    @Test(arguments: [false, true])
    func replacingAnUnreadableMemberRevokesConsentEvenAtTheSameCount(queued: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.unreadableItemIDs = ["one", "two", "trash"]
        try f.store.reloadItemsFromSharedStorage()
        let prompt = try f.deletion("a")
        let task = queued ? f.menu.confirm(prompt) : nil
        if queued { #expect(task != nil) }
        f.engine.storedItems[0].folderId = "b"
        f.engine.storedItems[1].folderId = "a"
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.state.pending == nil)
        #expect(f.menu.confirm(prompt) == nil)
        await task?.value
        #expect(f.engine.storedFolders.count == 3)
        let next = try f.deletion("a")
        f.engine.storedItems[3].revisionDate = "changed"
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.confirm(next) == nil)
        #expect(f.engine.storedFolders.count == 3)
    }

    @Test
    func replacingAMemberAtTheSameCountRevokesPendingAndQueuedDeletion() async throws {
        for queued in [false, true] {
            let f = try await Fixture()
            defer { f.cleanup() }
            let prompt = try f.deletion("a")
            let task = queued ? f.menu.confirm(prompt) : nil
            f.engine.storedItems[0].folderId = "b"
            f.engine.storedItems[1].folderId = "a"
            try f.store.reloadItemsFromSharedStorage()
            #expect(f.state.pending == nil)
            #expect(f.menu.title(for: prompt) == nil)
            #expect(f.menu.confirm(prompt) == nil)
            await task?.value
            #expect(f.engine.storedFolders.count == 3)
            #expect(f.engine.storedItems[0].folderId == "b")
            #expect(f.engine.storedItems[1].folderId == "a")
            let sameMember = try f.deletion("a")
            f.engine.storedItems[1].favorite.toggle()
            try f.store.reloadItemsFromSharedStorage()
            #expect(f.menu.confirm(sameMember) == nil)
            let refreshed = try f.deletion("a")
            f.engine.storedItems[3].folderId = nil
            try f.store.reloadItemsFromSharedStorage()
            #expect(f.menu.confirm(refreshed) == nil)
            #expect(f.engine.storedFolders.count == 3)
        }
    }

    @Test
    func failedSyncAndChangedFolderInvalidateOldConsentWithoutLosingTheSelection() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.model.selectedSection = .folder(id: "b")
        f.model.selectedItemId = "two"
        let approved = try f.deletion("b")
        f.focused = false
        #expect(f.menu.confirm(approved) == nil)
        f.engine.nextEditorSnapshotFailure = .Storage(message: "synthetic failure")
        await f.model.sync(store: f.store)
        f.focused = true
        #expect(f.model.errorMessage != nil)
        #expect(f.menu.resumeConfirmation() == nil)
        #expect(f.model.selectedSection == .folder(id: "b"))
        #expect(f.model.selectedItemId == "two")
        let old = try f.folder("b")
        f.menu.renameFolder(old)
        let form = try #require(f.menu.folderForm)
        f.engine.storedFolders[1].revisionDate = "2026-12-27"
        _ = try await f.store.sync()
        #expect(f.menu.submit(form, name: "Wrong") == nil)
        f.menu.cancel(form)
        f.menu.requestFolderDeletion(old)
        #expect(f.state.pending == nil)
        f.menu.create(in: old)
        #expect(f.model.presentedEditorMode == nil)
        f.engine.storedFolders.remove(at: 1)
        f.engine.storedItems[1].folderId = nil
        await f.menu.sync()
        #expect(f.model.selectedSection == .allItems)
        #expect(f.model.selectedItemId == "two")
        #expect(f.store.folderChoices.map(\.id) == ["a", "empty"])
    }

    @Test
    func failedWritesKeepSelectionAndRequireFreshCommands() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.model.selectedSection = .folder(id: "b")
        f.model.selectedItemId = "two"
        f.menu.renameFolder(try f.folder("b"))
        let form = try #require(f.menu.folderForm)
        f.engine.storedFolders[1].revisionDate = "new"
        await f.menu.submit(form, name: "Old")?.value
        #expect(f.model.errorMessage != nil)
        #expect(f.model.selectedSection == .folder(id: "b"))
        #expect(f.model.selectedItemId == "two")
        #expect(f.menu.submit(form, name: "Again") == nil)
        await f.menu.sync()
        let prompt = try f.deletion("b")
        f.engine.nextEditorSnapshotFailure = .Storage(message: "synthetic failure")
        await f.menu.confirm(prompt)?.value
        #expect(f.model.errorMessage != nil)
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.model.selectedSection == .folder(id: "b"))
        #expect(f.model.selectedItemId == "two")
        await f.menu.sync()
        #expect(f.model.selectedSection == .allItems)
        #expect(f.store.publishedItem(for: "two")?.folderId == nil)
    }

    @Test
    func navigationLockAndAccountReplacementCannotReviveFolderCommands() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        let old = try f.folder("a")
        let pending = try f.deletion("a")
        f.model.selectedSection = .folder(id: "b")
        f.model.selectedSection = .allItems
        #expect(menu.confirm(pending) == nil)
        menu.renameFolder(old)
        #expect(menu.folderForm == nil)
        let active = try f.folder("a")
        menu.renameFolder(active)
        let form = try #require(menu.folderForm)
        try await f.store.lock()
        try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        #expect(f.menu.folderForm == nil)
        #expect(f.menu.submit(form, name: "Wrong") == nil)
        f.menu.cancel(form)
        let beforeSwitch = try f.deletion("a")
        let empty = try #require(f.store.members(ofFolder: "empty"))
        try await f.signIn(email: "other@example.invalid")
        #expect(!f.store.hasCurrentMembers(empty, ofFolder: "empty"))
        #expect(f.menu.confirm(beforeSwitch) == nil)
        f.menu.requestFolderDeletion(active)
        #expect(f.state.pending == nil)
        #expect(f.engine.storedFolders.map(\.id) == ["a", "b", "empty"])
    }

    @Test
    func newItemUsesTheClickedFolderAndMoveDestinationsUseCurrentIDs() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.model.selectedSection = .folder(id: "b")
        menu.create(in: try f.folder("a"))
        let mode = try #require(f.model.presentedEditorMode)
        let editor = ItemEditorSession(store: f.store, model: f.model, mode: mode, initialFolderId: "b") { _ in true }
        #expect(editor.draft.folderId == "a")
        editor.cancel()
        #expect(f.engine.createdNewItems.isEmpty)
        menu.go(to: .allItems)
        f.model.selectedItemId = "other"
        let clicked = try #require(menu.rowTarget(for: ["two"]))
        let stale = try f.folder("a")
        f.engine.storedFolders[0].name = "Updated"
        _ = try await f.store.sync()
        #expect(menu.move(clicked, to: stale) == nil)
        let destination = try f.folder("a")
        await menu.move(clicked, to: destination)?.value
        #expect(f.store.publishedItem(for: "two")?.folderId == "a")
        #expect(f.model.selectedItemId == "other")
        let moved = try #require(menu.target(id: "two"))
        await menu.perform(.move(nil), on: moved)?.value
        #expect(f.store.publishedItem(for: "two")?.folderId == nil)
        #expect(f.store.publishedItem(for: "other")?.folderId == nil)
    }

    @Test
    func createAndMoveRequiresTheOriginalAuthorizationAcrossBothWrites() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gated = try #require(f.menu.target(id: "one"))
        f.menu.newFolder(moving: gated)
        #expect(f.menu.folderForm == nil)
        try await f.approve()
        let item = try #require(f.menu.target(id: "one"))
        f.menu.newFolder(moving: item)
        let form = try #require(f.menu.folderForm)
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let task = try #require(f.menu.submit(form, name: "Work"))
        try await gate.waitUntilEntered()
        f.model.endDetailReveal()
        gate.open()
        await task.value
        #expect(f.store.folders.count == 4)
        #expect(f.model.errorMessage == "Folder created. The item was not moved.")
        #expect(f.store.publishedItem(for: "one")?.folderId == "a")
        #expect(!f.menu.copy(.password, on: item))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
        #expect(f.menu.submit(form, name: "Again") == nil)
    }

    @Test
    func newFolderWorksWithoutExistingDestinationsAndMovesOnlyTheClickedItem() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedFolders = []
        for index in f.engine.storedItems.indices { f.engine.storedItems[index].folderId = nil }
        _ = try await f.store.sync()
        f.model.selectedItemId = "other"
        let clicked = try #require(f.menu.rowTarget(for: ["two"]))
        f.menu.newFolder(moving: clicked)
        let move = try #require(f.menu.folderForm)
        await f.menu.submit(move, name: "New")?.value
        let created = try #require(f.store.folders.first)
        #expect(f.store.publishedItem(for: "two")?.folderId == created.id)
        #expect(f.store.publishedItem(for: "other")?.folderId == nil)
        #expect(f.model.selectedItemId == "other")
        f.menu.newFolder()
        let form = try #require(f.menu.folderForm)
        await f.menu.submit(form, name: "New")?.value
        let second = try #require(f.store.folders.last)
        #expect(second.id != created.id)
        #expect(f.model.selectedSection == .folder(id: second.id))
        #expect(f.model.selectedItemId == nil)
    }

    @Test
    func missingDestinationBlocksNewItemSaveUntilExplicitlyReassigned() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.menu.create(in: try f.folder("empty"))
        let mode = try #require(f.model.presentedEditorMode)
        let editor = ItemEditorSession(store: f.store, model: f.model, mode: mode) { _ in true }
        editor.draft.name = "New"
        f.engine.storedFolders.removeLast()
        _ = try await f.store.sync()
        f.menu.reconcileFolderSelection()
        #expect(editor.draft.folderId == "empty")
        #expect(!editor.permits(.save))
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.isEmpty)
        editor.draft.folderId = "b"
        let task = try #require(editor.save())
        await task.value
        #expect(f.engine.createdNewItems.count == 1)
        #expect(f.engine.createdNewItems.first?.folderId == "b")
    }

    @Test(arguments: [false, true])
    func editingRequiresAReplacementForARemovedDestination(syncBeforeSave: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let editor = try f.edit("two")
        editor.draft.favorite = true
        #expect(editor.permits(.save))
        editor.draft.folderId = "empty"
        let queued = try #require(editor.save())
        f.engine.storedFolders.removeLast()
        if syncBeforeSave { _ = try await f.store.sync() }
        await queued.value
        #expect(f.engine.storedItems[1].folderId == "b")
        #expect(!f.engine.storedItems[1].favorite)
        if !syncBeforeSave { _ = try await f.store.sync() }
        #expect(!editor.permits(.save))
        #expect(editor.save() == nil)
        editor.draft.folderId = "a"
        let saving = try #require(editor.save())
        await saving.value
        #expect(f.engine.storedItems[1].folderId == "a")
        #expect(f.engine.storedItems[1].favorite)
    }

    @Test
    func unrelatedEditPreservesAnUnknownOriginalFolder() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems[1].folderId = "unknown"
        try f.store.reloadItemsFromSharedStorage()
        let editor = try f.edit("two")
        editor.draft.favorite = true
        let saving = try #require(editor.save())
        await saving.value
        #expect(f.engine.storedItems[1].folderId == "unknown")
        #expect(f.engine.storedItems[1].favorite)
    }

    @Test
    func invalidIdentitiesSharedItemsAndTrashDoNotOfferMoveOrFolderWrites() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let repeated = try #require(f.engine.storedFolders.first)
        f.engine.storedFolders.append(repeated)
        f.engine.storedFolders.append(FfiVaultFolder(id: "../bad", name: "Bad", creationDate: nil, revisionDate: nil))
        f.engine.storedItems[1].organizationId = "org"
        f.engine.storedItems[2].collectionIds = ["collection"]
        _ = try await f.store.sync()
        #expect(f.menu.folderTarget(for: [.folder(id: "a")]) == nil)
        #expect(f.menu.folderTarget(for: [.folder(id: "../bad")]) == nil)
        for id in ["two", "other", "trash"] {
            f.model.selectedSection = id == "trash" ? .trash : .allItems
            let item = try #require(f.menu.target(id: id))
            #expect(!item.canMove)
            #expect(f.menu.perform(.move("empty"), on: item) == nil)
            f.menu.newFolder(moving: item)
            #expect(f.menu.folderForm == nil)
        }
    }

    @Test
    func movingTheSelectedItemOutOfItsFolderRetiresTheDetailAndOldCopy() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.model.selectedSection = .folder(id: "a")
        try await f.approve()
        let item = try #require(f.menu.target(id: "one"))
        let destination = try f.folder("b")
        let task = try #require(f.menu.move(item, to: destination))
        await task.value
        #expect(f.store.publishedItem(for: "one")?.folderId == "b")
        #expect(f.model.selectedSection == .folder(id: "a"))
        #expect(f.model.selectedItemId == nil)
        #expect(!f.menu.copy(.password, on: item))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func interruptedCreateCannotMoveAReplacementOrChangeAccounts() async throws {
        for switched in [false, true] {
            let f = try await Fixture()
            defer { f.cleanup() }
            f.model.selectedItemId = "two"
            let before = try #require(f.menu.target(id: "two"))
            f.menu.newFolder(moving: before)
            let form = try #require(f.menu.folderForm)
            let gate = TrashMoveGate()
            defer { gate.open() }
            f.engine.holdNextEditorSnapshot(at: gate)
            let writing = try #require(f.menu.submit(form, name: "Created"))
            try await gate.waitUntilEntered()
            if switched {
                try await f.signIn(email: "replacement@example.invalid")
            } else {
                f.engine.storedItems[1].name = "Replacement"
                try f.store.reloadItemsFromSharedStorage()
            }
            gate.open()
            await writing.value
            if switched { #expect(f.model.errorMessage == nil) }
            #expect(f.engine.storedItems[1].folderId == "b")
            #expect(f.store.publishedItem(for: "two")?.folderId == "b")
            #expect(f.model.selectedSection == .allItems)
            #expect(f.menu.folderForm == nil)
            #expect(f.menu.submit(form, name: "Again") == nil)
            #expect(f.harness.pasteboard.string(forType: .string) == nil)
        }
    }

    @Test
    func queuedRenameAndDeleteCannotFollowAnotherWindowOrStore() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let other = try await Fixture()
        defer { other.cleanup() }
        let empty = try #require(f.store.members(ofFolder: "empty"))
        #expect(!other.store.hasCurrentMembers(empty, ofFolder: "empty"))
        #expect(!f.store.hasCurrentMembers(empty, ofFolder: "a"))
        let folder = try f.folder("a")
        other.menu.renameFolder(folder)
        other.menu.requestFolderDeletion(folder)
        #expect(other.menu.folderForm == nil)
        #expect(other.state.pending == nil)
        f.menu.renameFolder(folder)
        let edit = try #require(f.menu.folderForm)
        let write = try #require(f.menu.submit(edit, name: "Wrong"))
        f.focused = false
        await write.value
        f.focused = true
        #expect(f.engine.storedFolders[0].name == "Work")
        let pending = try f.deletion("a")
        let task = try #require(f.menu.confirm(pending))
        f.model.presentation.menuState = other.state
        await task.value
        #expect(f.engine.storedFolders.count == 3)
        #expect(other.engine.storedFolders.count == 3)
    }

    @Test
    func editedRowSourcesSurviveARemovedFolderAndDestinationRetry() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let field = FfiVaultField(name: "Repeated", fieldType: .text, value: nil, linkedId: nil)
        let address = FfiVaultLoginUri(uri: "https://repeated.invalid", matchType: nil)
        f.engine.storedItems[1].fields = [field, field]
        f.engine.storedItems[1].login?.uris = [address, address, address]
        try f.store.reloadItemsFromSharedStorage()
        let original = f.engine.storedItems[1]
        let editor = try f.edit("two")
        let draft = editor.draft
        try #require(draft.customFields.count == 2 && draft.loginUris.count == 3)
        draft.removeCustomField(id: draft.customFields[0].id)
        draft.customFields.append(EditableCustomField(name: "Repeated"))
        draft.loginUris.swapAt(0, 2)
        draft.removeLoginUri(id: draft.loginUris[1].id)
        draft.folderId = "empty"
        f.engine.storedFolders.removeLast()
        let rejected = try #require(editor.save())
        await rejected.value
        let unchanged = f.engine.storedItems[1] == original
        #expect(unchanged)
        #expect(f.engine.editedFieldSources == nil)
        #expect(f.engine.editedUriSources == nil)
        #expect(f.model.presentedEditorMode?.draft === draft)
        draft.folderId = "a"
        let retry = try #require(editor.save())
        await retry.value
        #expect(f.model.presentedEditorMode == nil)
        #expect(f.engine.storedItems[1].folderId == "a")
        let fields = try #require(f.engine.editedFieldSources)
        let uris = try #require(f.engine.editedUriSources)
        #expect(fields == [1, nil])
        #expect(uris == [2, 0])
    }
}
