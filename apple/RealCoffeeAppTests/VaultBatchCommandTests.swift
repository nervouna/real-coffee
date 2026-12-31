import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultBatchCommandTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let state = VaultMenuState()
        var focused = true
        var engine: TestVaultEngine { harness.engine }
        var store: VaultStore { harness.store }
        var menu: VaultMenuContext {
            VaultMenuContext(store: store, model: model, state: state) { [weak self] in
                self?.focused == true
            }
        }

        init() async throws {
            engine.storedFolders = [
                FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil),
                FfiVaultFolder(id: "home", name: "Home", creationDate: nil, revisionDate: nil),
            ]
            var protected = TestFixtures.login(id: "protected", name: "Protected")
            protected.reprompt = 1
            engine.storedItems = [
                TestFixtures.login(id: "a", name: "Alpha", folderId: "work"),
                TestFixtures.login(id: "b", name: "Bravo", folderId: "work", favorite: true),
                TestFixtures.login(id: "c", name: "Charlie", uri: "https://example.invalid"),
                protected,
                TestFixtures.sshKey(id: "ssh", name: "SSH"),
            ]
            try await signIn()
        }

        func signIn(email: String = "selection@example.invalid") async throws {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: email, masterPassword: engine.expectedMasterPassword
            )
        }

        var selection: Binding<Set<String>> {
            menu.itemSelection(for: model.filteredItems(in: store))
        }

        func select(_ ids: Set<String>) {
            selection.wrappedValue = ids
        }

        func target(_ ids: Set<String>? = nil) throws -> VaultBatchTarget {
            try #require(menu.batchTarget(for: ids))
        }

        func stageTrash() throws -> VaultMenuPrompt {
            menu.perform(.trash, on: try target())
            return try #require(state.pending)
        }

        func cleanup() {
            harness.cleanup()
        }
    }

    private func deleteKey(repeated: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
            isARepeat: repeated, keyCode: 51
        ))
    }

    @Test(arguments: [false, true])
    func selectingMultipleRowsRetiresTheDetailAndEverySingleItemAction(_ clearFirst: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["c"])
        let menu = f.menu
        let model = f.model
        let access = try #require(VaultDetailAccess(store: f.store, model: model, id: "c"))
        let copy = try #require(menu.fieldCopy(.password, access: access))
        let large = try #require(access.largeTypeAction("password"))
        let single = try #require(menu.target(id: "c"))
        let login = try #require(model.selectedItem(in: f.store))
        let ssh = try #require(f.store.publishedItem(for: "ssh"))
        let before = f.harness.pasteboard.changeCount
        access.togglePrimary()
        large()
        #expect(model.largeTypePage(store: f.store) != nil)
        f.select(["a", "b"])
        #expect(model.selectedItemId == nil)
        let hidden = model.selectedItem(in: f.store) == nil
        let revealed = model.isRevealed(login, store: f.store)
        let copied = model.copySecret("synthetic", of: login, store: f.store)
        let publicKey = model.copySshPublicKey(of: ssh, store: f.store)
        let fingerprint = model.copySshFingerprint(of: ssh, store: f.store)
        let edited = model.beginEditing(login, store: f.store)
        #expect(hidden)
        #expect(!access.canReadFields)
        #expect(!access.primaryVisible)
        #expect(!revealed)
        #expect(!copied)
        #expect(!publicKey)
        #expect(!fingerprint)
        #expect(!edited)
        #expect(menu.target(id: "a") == nil)
        #expect(menu.rowTarget(for: ["c"]) == nil)
        #expect(!menu.copy(.password, on: single, clickedRow: true))
        var opened = false
        for action in [VaultItemCommand.edit, .duplicate, .website, .reveal, .largeType, .trash] {
            menu.perform(action, on: single) { _ in opened = true }
        }
        copy.perform()
        large()
        #expect(!opened)
        #expect(f.state.pending == nil)
        #expect(model.presentedEditorMode == nil)
        #expect(model.largeTypePage(store: f.store) == nil)
        #expect(f.selection.wrappedValue == ["a", "b"])
        if clearFirst {
            f.select([])
            copy.perform()
            large()
            #expect(f.selection.wrappedValue.isEmpty)
            #expect(model.largeTypePage(store: f.store) == nil)
            #expect(f.harness.pasteboard.changeCount == before)
        }
        f.select(["c"])
        copy.perform()
        large()
        #expect(!access.isCurrent)
        #expect(!menu.canUse(single))
        #expect(f.harness.pasteboard.changeCount == before)
        #expect(model.largeTypePage(store: f.store) == nil)
        #expect(menu.target(id: "c")?.permits(.edit) == true)
    }

    @Test(arguments: [false, true], [false, true])
    func verificationCannotCrossAMultipleSelectionAndReturn(_ biometric: Bool, clearFirst: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let gate = TrashMoveGate()
        defer { gate.open() }
        if biometric {
            let deadline = ContinuousClock.now + .seconds(10)
            while !f.store.canVerifyWithBiometrics {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(5))
            }
            f.harness.keychainBackend.authenticationGate = { gate.pass() }
        } else {
            f.engine.repromptGate = gate
        }
        f.select(["protected"])
        let item = try #require(f.model.selectedItem(in: f.store))
        let pending = Task {
            if biometric {
                return await f.model.submitRepromptBiometrics(for: item, store: f.store)
            }
            f.model.repromptPassword = f.engine.expectedMasterPassword
            return await f.model.submitRepromptPassword(for: item, store: f.store)
        }
        try await gate.waitUntilEntered()
        f.select(["protected", "a"])
        let field = try #require(f.model.largeTypeField(id: "password", of: item))
        f.model.showInLargeType(field, of: item, store: f.store)
        #expect(f.model.selectedItemId == nil)
        if clearFirst { f.select([]) }
        f.select(["protected"])
        gate.open()
        let verified = await pending.value
        #expect(!verified)
        let exposed = f.model.isRevealed(item, store: f.store)
        #expect(!exposed)
        f.model.repromptPassword = f.engine.expectedMasterPassword
        let fresh = await f.model.submitRepromptPassword(for: item, store: f.store)
        try #require(fresh)
        let authorized = try #require(f.menu.target(id: item.id))
        f.select(["protected", "b"])
        let mixed = try f.target()
        #expect(!mixed.canMove)
        let folder = try #require(f.menu.folderTarget(for: [.folder(id: "home")]))
        #expect(f.menu.perform(.move(folder), on: mixed) == nil)
        f.menu.newFolder(moving: mixed)
        #expect(f.menu.folderForm == nil)
        #expect(mixed.changes(for: .trash).count == 2)
        #expect(mixed.changes(for: .favorite(true)).count == 1)
        if clearFirst {
            let favorite = try #require(f.menu.perform(.favorite(true), on: mixed))
            await favorite.value
            #expect(f.store.publishedItem(for: item.id)?.favorite == true)
            f.select([])
        }
        f.select(["protected"])
        let revived = f.model.isRevealed(item, store: f.store)
        #expect(!revived)
        #expect(f.menu.target(id: item.id)?.authorized == false)
        #expect(!f.menu.copy(.password, on: authorized))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test(arguments: [false, true])
    func aDetailTrashRequestCannotFollowASelectionRoundTrip(_ queued: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["c"])
        let item = try #require(f.model.selectedItem(in: f.store))
        let target = try #require(f.model.requestTrash(item, from: .detail, store: f.store))
        let task = queued ? f.model.confirmTrash(target, store: f.store) : nil
        f.select(["a", "b"])
        let invalid = f.model.requestTrash(item, from: .list, store: f.store)
        #expect(invalid == nil)
        f.select(["c"])
        #expect(f.model.pendingTrash == nil)
        #expect(f.model.confirmTrash(target, store: f.store) == nil)
        await task?.value
        #expect(f.store.deletedItems.isEmpty)
    }

    @Test
    func aFilteredOutSingleRowRetiresItsCallbacksWithoutTransferringApproval() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["protected"])
        let item = try #require(f.model.selectedItem(in: f.store))
        f.model.repromptPassword = f.engine.expectedMasterPassword
        let approved = await f.model.submitRepromptPassword(for: item, store: f.store)
        try #require(approved)
        let access = try #require(VaultDetailAccess(store: f.store, model: f.model, id: item.id))
        let copy = try #require(f.menu.fieldCopy(.password, access: access))
        let show = try #require(access.largeTypeAction("password"))
        f.model.searchQuery = "Charlie"
        let hidden = f.menu.visibleDetail == nil
        #expect(hidden)
        #expect(!access.canReadFields)
        show()
        #expect(f.model.largeTypePage(store: f.store) == nil)
        f.model.searchQuery = ""
        show()
        copy.perform()
        #expect(f.model.largeTypePage(store: f.store) == nil)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
        #expect(f.menu.target(id: item.id)?.authorized == true)
    }

    @Test
    func protectedEnvironmentApprovalAndExportCannotFollowAMultipleSelection() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        var protected = TestFixtures.secureNote(id: "one", name: "First", notes: "MODE=one", folderId: "work")
        protected.reprompt = 1
        f.engine.storedItems = [
            protected,
            TestFixtures.secureNote(id: "two", name: "Second", notes: "FLAG=one\nFLAG=two", folderId: "work"),
            TestFixtures.secureNote(id: "plain", name: "Other", notes: "Ordinary text", folderId: "work"),
        ]
        try f.store.reloadItemsFromSharedStorage()
        f.menu.go(to: .environments)
        f.model.selectedFolderId = "work"
        #expect(f.store.publishedNoteSubtitle(for: "one") == nil)
        #expect(f.store.publishedNoteSubtitle(for: "two") == "2 variables")
        f.select(["one"])
        f.model.repromptPassword = f.engine.expectedMasterPassword
        let approved = await f.model.submitRepromptPassword(for: protected, store: f.store)
        try #require(approved)
        let access = try #require(VaultDetailAccess(store: f.store, model: f.model, id: "one"))
        let content = ItemNotesContent.make(for: access, store: f.store, model: f.model)
        guard case .environment(let note) = content else {
            Issue.record("Expected an approved environment")
            return
        }
        let export = try #require(note.beginExport())
        #expect(note.toggle(1))
        let before = f.harness.pasteboard.changeCount
        f.select(["one", "two"])
        let target = try f.target(["one"])
        #expect(target.count == 2)
        #expect(!target.canMove)
        #expect(f.menu.batchTarget(for: ["plain"]) == nil)
        #expect(f.menu.target(id: "one") == nil)
        #expect(note.rows.isEmpty)
        #expect(!note.copy(.all))
        #expect(!note.toggleSource())
        await f.menu.perform(.favorite(true), on: target)?.value
        #expect(f.store.items.filter(\.favorite).map(\.id) == ["one", "two"])
        #expect(f.selection.wrappedValue == ["one", "two"])
        f.select(["one"])
        #expect(f.menu.target(id: "one")?.authorized == false)
        let published = try await export.finish(.OK, url: nil)
        #expect(!published)
        #expect(f.harness.pasteboard.changeCount == before)
    }

    @Test
    func returningToTheSavedEnvironmentFilterDoesNotReviveSingleOrBatchSelection() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems = [
            TestFixtures.secureNote(id: "one", name: "First", notes: "KEY=one", folderId: "work"),
            TestFixtures.secureNote(id: "two", name: "Second", notes: "KEY=two", folderId: "work"),
        ]
        try f.store.reloadItemsFromSharedStorage()
        f.menu.go(to: .environments)
        f.model.selectedFolderId = "work"
        f.select(["one"])
        let binding = f.selection
        let old = try #require(f.menu.target(id: "one"))
        f.engine.storedItems[0].folderId = "home"
        try f.store.reloadItemsFromSharedStorage()
        f.engine.storedItems[0].folderId = "work"
        try f.store.reloadItemsFromSharedStorage()
        binding.wrappedValue = ["one"]
        #expect(f.model.selectedItemId == nil)
        #expect(f.selection.wrappedValue.isEmpty)
        #expect(!f.menu.canUse(old))
        f.select(["one"])
        #expect(f.model.selectedItemId == "one")
        f.select(["one", "two"])
        let prompt = try f.stageTrash()
        f.engine.storedItems[1].notes = "Ordinary text"
        try f.store.reloadItemsFromSharedStorage()
        f.engine.storedItems[1].notes = "KEY=two"
        try f.store.reloadItemsFromSharedStorage()
        #expect(f.menu.selectionNeedsRepair)
        #expect(f.selection.wrappedValue.isEmpty)
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.store.deletedItems.isEmpty)
        f.model.selectedSection = .secureNotes
        f.model.selectedSection = .environments
        #expect(f.model.listSelection.ids.isEmpty)
    }

    @Test
    func delayedImportAndDuplicateSaveCannotOutliveASelectionRoundTrip() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: 160), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let responder = VaultImportResponder(menu: f.menu) { f.harness.pasteboard }
        f.state.marker.importer = responder
        window.contentView?.addSubview(f.state.marker)
        defer { f.state.marker.removeFromSuperview() }
        f.select(["a", "b"])
        let pending = try #require(responder.begin())
        f.select(["a"])
        f.select(["a", "b"])
        pending.finish(Data("MODE=one".utf8), from: .paste)
        #expect(f.model.presentedEditorMode == nil)
        let batch = try f.target()
        let current = try #require(responder.begin())
        current.finish(Data("MODE=one".utf8), from: .paste)
        let draft = try #require(f.model.presentedEditorMode?.draft)
        #expect(draft.cipherType == .secureNote)
        f.model.presentedEditorMode = nil
        #expect(draft.notes.isEmpty)
        #expect(f.menu.perform(.favorite(true), on: batch) == nil)
        f.select(["a"])
        let single = try #require(f.menu.target(id: "a"))
        f.menu.perform(.duplicate, on: single)
        let mode = try #require(f.model.presentedEditorMode)
        let editor = ItemEditorSession(store: f.store, model: f.model, mode: mode) { _ in true }
        let queued = try #require(editor.save())
        #expect(editor.save() == nil)
        f.select(["a", "b"])
        f.select(["a"])
        await queued.value
        #expect(!editor.draftState.showsDraft)
        #expect(editor.save() == nil)
        #expect(f.engine.createdNewItems.isEmpty)
        f.model.presentedEditorMode = nil
    }

    @Test
    func quickAccessRetainsItsIndependentSelectionAndRejectsOldHandoffs() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let quick = QuickAccessViewModel()
        quick.mainModel = f.model
        await quick.prepareForPresentation(store: f.store)
        defer { quick.handleDidDismiss() }
        quick.selectedItemId = "c"
        let website = try #require(quick.commandTarget(in: f.store))
        #expect(quick.websiteAction(for: website, store: f.store) == .website)
        quick.selectedItemId = "protected"
        let protected = try #require(quick.commandTarget(in: f.store))
        #expect(quick.websiteAction(for: protected, store: f.store) == .verify)
        #expect(f.selection.wrappedValue == ["a", "b"])
        f.model.openItemFromQuickAccess(id: "c", in: f.store)
        #expect(f.selection.wrappedValue == ["c"])
        #expect(quick.websiteAction(for: protected, store: f.store) == nil)
    }

    @Test
    func commandDeleteRespectsTextSelectionSheetAndWindowFocus() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let target = try f.target()
        let key = try deleteKey()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(f.state.marker)
        let text = NSTextView(frame: content.bounds)
        text.string = "sample"
        content.addSubview(text)
        try #require(window.makeFirstResponder(text))
        f.menu.perform(.trash, on: target, event: key)
        #expect(f.state.pending == nil)
        text.isEditable = false
        text.isSelectable = true
        text.setSelectedRange(NSRange(location: 0, length: 3))
        f.menu.perform(.trash, on: target, event: key)
        #expect(f.state.pending == nil)
        #expect(text.selectedRange().length == 3)
        try #require(window.makeFirstResponder(nil))
        f.model.isGeneratorPresented = true
        f.menu.perform(.trash, on: target, event: key)
        f.model.isGeneratorPresented = false
        f.focused = false
        f.menu.perform(.trash, on: target, event: key)
        #expect(f.state.pending == nil)
        #expect(f.store.deletedItems.isEmpty)
    }

    @Test(arguments: [false, true])
    func keyboardAndClickedRowsShareOneCountedCancellableTrashRequestAndRestore(_ keyboard: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["c"])
        f.select(["a", "b"])
        let selected = try f.target()
        let clicked = try f.target(["a"])
        #expect(selected == clicked)
        let context = try f.target(["b", "a"])
        #expect(selected == context)
        #expect(f.menu.batchTarget(for: []) == nil)
        #expect(f.menu.batchTarget(for: ["a", "c"]) == nil)
        f.menu.perform(.trash, on: selected, event: try deleteKey(repeated: true))
        #expect(f.state.pending == nil)
        f.menu.perform(.trash, on: selected, event: try deleteKey())
        let first = try #require(f.state.pending)
        #expect(f.menu.title(for: first) == "Move 2 items to Trash?")
        #expect(first.command == "Move to Trash")
        f.menu.cancel(first)
        #expect(f.menu.confirm(first) == nil)
        #expect(f.menu.submitBatch(.trash, on: selected, confirmation: first) == nil)
        #expect(f.store.deletedItems.isEmpty)
        if keyboard {
            f.menu.perform(.trash, on: selected, event: try deleteKey())
        } else {
            f.menu.perform(.trash, on: clicked)
        }
        let second = try #require(f.state.pending)
        f.focused = false
        #expect(f.menu.confirm(second) == nil)
        #expect(f.menu.resumeConfirmation() == nil)
        f.focused = true
        let task = try #require(f.menu.resumeConfirmation())
        #expect(f.menu.confirm(second) == nil)
        #expect(f.menu.resumeConfirmation() == nil)
        await task.value
        #expect(f.store.deletedItems.map(\.id).sorted() == ["a", "b"])
        #expect(f.store.publishedItem(for: "c")?.deletedDate == nil)
        #expect(f.selection.wrappedValue.isEmpty)
        f.menu.go(to: .trash)
        f.select(["a", "b"])
        let trashed = try f.target()
        #expect(!trashed.canMove)
        #expect(trashed.changes(for: .trash).isEmpty)
        #expect(trashed.changes(for: .favorite(true)).isEmpty)
        #expect(trashed.changes(for: .restore).count == 2)
        await f.menu.perform(.restore, on: trashed)?.value
        #expect(f.store.deletedItems.isEmpty)
        #expect(f.store.items.count == 5)
        #expect(f.selection.wrappedValue.isEmpty)
    }

    @Test
    func secondaryClickOutsideSelectionActsOnlyOnThatRowWithoutBindingTheKeyboard() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let clicked = try f.target(["c"])
        #expect(clicked.changes(for: .trash).map(\.itemId) == ["c"])
        f.menu.perform(.trash, on: clicked, event: try deleteKey())
        #expect(f.state.pending == nil)
        f.menu.perform(.trash, on: clicked)
        let prompt = try #require(f.state.pending)
        #expect(f.menu.title(for: prompt) == "Move 1 item to Trash?")
        await f.menu.confirm(prompt)?.value
        #expect(f.store.deletedItems.map(\.id) == ["c"])
        #expect(f.selection.wrappedValue == ["a", "b"])
        #expect(f.model.selectedItemId == nil)
    }

    @Test
    func mixedFavoritesAndFoldersChangeOnlyRowsThatNeedTheRequestedValue() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let mixed = try f.target()
        let current = f.store.itemVersion(for: "b")
        #expect(mixed.changes(for: .favorite(true)).map(\.itemId) == ["a"])
        #expect(mixed.changes(for: .favorite(false)).map(\.itemId) == ["b"])
        await f.menu.perform(.favorite(true), on: mixed)?.value
        #expect(f.store.itemVersion(for: "b") == current)
        #expect(f.store.items.filter(\.favorite).map(\.id) == ["a", "b"])
        #expect(f.menu.perform(.favorite(false), on: mixed) == nil)
        let all = try f.target()
        #expect(all.changes(for: .favorite(true)).isEmpty)
        await f.menu.perform(.favorite(false), on: all)?.value
        let favorites = f.store.items.filter(\.favorite).map(\.id)
        #expect(favorites.isEmpty)
        let move = try f.target()
        let work = try #require(f.menu.folderTarget(for: [.folder(id: "work")]))
        #expect(f.menu.perform(.move(work), on: move) == nil)
        await f.menu.perform(.move(nil), on: move)?.value
        let assignments = f.store.items.compactMap(\.folderId)
        #expect(assignments.isEmpty)
        f.menu.newFolder(moving: try f.target())
        let form = try #require(f.menu.folderForm)
        #expect(form.command == "Create and Move 2 Items")
        let submit = try #require(f.menu.submit(form, name: "Project"))
        await submit.value
        let folder = try #require(f.store.folders.last)
        #expect(folder.name == "Project")
        #expect(f.store.items.filter { $0.folderId == folder.id }.map(\.id) == ["a", "b"])
        #expect(f.selection.wrappedValue == ["a", "b"])
        f.menu.go(to: .folder(id: folder.id))
        f.select(["a", "b"])
        let home = try #require(f.menu.folderTarget(for: [.folder(id: "home")]))
        await f.menu.perform(.move(home), on: try f.target())?.value
        #expect(f.store.items.filter { $0.folderId == "home" }.map(\.id) == ["a", "b"])
        #expect(f.selection.wrappedValue.isEmpty)
    }

    @Test
    func filteredOutAmbiguousAndByteDifferentIDsCannotBecomeTargets() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let original = f.selection
        f.model.searchQuery = "Alpha"
        original.wrappedValue = ["a", "b"]
        #expect(f.selection.wrappedValue.isEmpty)
        f.select(["a", "b"])
        #expect(f.menu.batchTarget() == nil)
        f.model.searchQuery = ""
        f.engine.storedItems.append(TestFixtures.login(id: "é", name: "Unicode"))
        f.engine.storedItems.append(TestFixtures.login(id: "c", name: "Ambiguous"))
        try f.store.reloadItemsFromSharedStorage()
        f.select(["a", "e\u{301}"])
        #expect(f.menu.batchTarget() == nil)
        f.select(["a", "c"])
        #expect(f.menu.batchTarget() == nil)
        f.select(["a", "é"])
        #expect(f.menu.batchTarget(for: ["e\u{301}"]) == nil)
        let exact = try f.target(["é"])
        #expect(exact.changes(for: .trash).count == 2)
        let stale = f.selection
        f.model.selectedItemId = nil
        stale.wrappedValue = ["a", "é"]
        #expect(f.menu.batchTarget() == nil)
        #expect(f.menu.perform(.favorite(true), on: exact) == nil)
        #expect(f.store.publishedItem(for: "a")?.favorite == false)
    }

    @Test(arguments: [false, true])
    func sharedMembershipDisablesWritesWithoutSilentlyShrinkingTheSelection(_ organization: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        if organization {
            f.engine.storedItems[0].organizationId = "org"
        } else {
            f.engine.storedItems[0].collectionIds = ["collection"]
        }
        try f.store.reloadItemsFromSharedStorage()
        f.select(["a", "b"])
        let mixed = try f.target()
        #expect(!mixed.canMove)
        for command in [VaultBatchCommand.favorite(true), .favorite(false), .move(nil), .trash, .restore] {
            #expect(mixed.changes(for: command).isEmpty)
            #expect(f.menu.perform(command, on: mixed) == nil)
        }
        #expect(f.state.pending == nil)
        #expect(f.store.items.filter(\.favorite).map(\.id) == ["b"])
    }

    enum Interruption: CaseIterable, Sendable {
        case selection, clear, search, section, filter, sync, replace, lock, account, store, revoke
    }

    @Test(arguments: Interruption.allCases, [false, true])
    func staleOrQueuedConsentNeverFollowsAReturnToTheSameIDs(_ change: Interruption, queued: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let other = change == .store ? try await Fixture() : nil
        defer { other?.cleanup() }
        let calls = TrashMoveGate()
        calls.open()
        f.engine.trashMoveGate = calls
        f.select(["a", "b"])
        let target = try f.target()
        let prompt = try f.stageTrash()
        let task = queued ? f.menu.confirm(prompt) : nil
        switch change {
        case .selection:
            f.select(["a", "c"])
            f.select(["a", "b"])
            #expect(f.selection.wrappedValue == ["a", "b"])
        case .clear:
            f.select([])
            f.select(["a", "b"])
            #expect(f.selection.wrappedValue == ["a", "b"])
        case .search:
            f.model.searchQuery = "Charlie"
            f.model.searchQuery = ""
        case .section:
            f.model.selectedSection = .cards
            f.model.selectedSection = .allItems
        case .filter:
            f.model.selectedFolderId = "home"
            f.model.selectedFolderId = nil
        case .sync:
            f.engine.nextEditorSnapshotFailure = .Storage(message: "fixture")
            await f.model.sync(store: f.store)
        case .replace:
            let original = f.engine.storedItems
            f.engine.storedItems[1].organizationId = "org"
            try f.store.reloadItemsFromSharedStorage()
            f.engine.storedItems = original
            try f.store.reloadItemsFromSharedStorage()
        case .lock:
            try await f.store.lock()
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        case .account:
            try await f.signIn(email: "next@example.invalid")
        case .store:
            let other = try #require(other)
            _ = f.model.selectedItem(in: other.store)
            _ = f.model.selectedItem(in: f.store)
        case .revoke:
            f.model.endDetailReveal()
        }
        #expect(f.menu.confirm(prompt) == nil)
        await task?.value
        #expect(f.menu.title(for: prompt) == nil)
        #expect(f.menu.perform(.favorite(true), on: target) == nil)
        #expect(calls.enteredCount == 0)
        #expect(f.store.deletedItems.isEmpty)
        #expect(f.store.publishedItem(for: "a")?.favorite == false)
    }

    @Test
    func anOptimisticTrashRowDoesNotAuthorizeABatchRestore() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        try await f.store.softDeleteItem(id: "a")
        f.menu.go(to: .trash)
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.trashMoveGate = gate
        let moving = Task { try await f.store.softDeleteItem(id: "b") }
        try await gate.waitUntilEntered()
        f.select(["a", "b"])
        #expect(f.menu.batchTarget() == nil)
        gate.open()
        try await moving.value
        #expect(gate.enteredCount == 1)
        #expect(f.store.deletedItems.map(\.id).sorted() == ["a", "b"])
    }

    @Test
    func aRefreshDuringApprovalRetiresTheConfirmedSetEvenWhenNothingChanges() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let prompt = try f.stageTrash()
        f.focused = false
        #expect(f.menu.confirm(prompt) == nil)
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let sync = Task { try await f.store.sync() }
        try await gate.waitUntilEntered()
        f.focused = true
        #expect(f.menu.resumeConfirmation() == nil)
        gate.open()
        _ = try await sync.value
        #expect(f.menu.resumeConfirmation() == nil)
        #expect(f.state.pending == nil)
        #expect(f.store.deletedItems.isEmpty)
    }

    @Test(arguments: [false, true])
    func aQueuedMoveRejectsARemovedDestinationBeforeWriting(afterFirstWrite: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        let selected = try f.target()
        let home = try #require(f.menu.folderTarget(for: [.folder(id: "home")]))
        let before = f.engine.syncCallCount
        let gate = TrashMoveGate()
        defer { gate.open() }
        if afterFirstWrite { f.engine.holdNextEditorSnapshot(at: gate) }
        let move = try #require(f.menu.perform(.move(home), on: selected))
        if afterFirstWrite {
            try await gate.waitUntilEntered()
            #expect(f.engine.storedItems[0].folderId == "home")
        }
        try f.engine.deleteFolder(folder: home.choice.folder, expectedEpoch: nil)
        #expect(f.store.folderChoice(id: "home") != nil)
        gate.open()
        await move.value
        let firstFolder: String? = afterFirstWrite ? nil : "work"
        #expect(f.engine.storedItems[0].folderId == firstFolder)
        #expect(f.engine.storedItems[1].folderId == "work")
        #expect(f.engine.syncCallCount == before + 1)
        #expect(f.store.folderChoice(id: "home") == nil)
        let confirmed = afterFirstWrite ? 1 : 0
        #expect(f.menu.batchError?.contains("\(confirmed) of 2 changes confirmed.") == true)
    }

    @Test
    func batchFavoritesPreserveAnUnknownOriginalFolder() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems[0].folderId = "unknown"
        try f.store.reloadItemsFromSharedStorage()
        f.select(["a", "c"])
        let selected = try f.target()
        let task = try #require(f.menu.perform(.favorite(true), on: selected))
        await task.value
        #expect(f.engine.storedItems[0].favorite)
        #expect(f.engine.storedItems[0].folderId == "unknown")
        #expect(f.engine.storedItems[2].favorite)
        #expect(f.menu.batchError == nil)
    }

    @Test
    func aChangedFolderOrPermissionStopsTheRemainingMoves() async throws {
        for destinationChanged in [false, true] {
            let f = try await Fixture()
            defer { f.cleanup() }
            f.model.selectedSection = .folder(id: "work")
            f.select(["a", "b"])
            let selected = try f.target()
            let home = try #require(f.menu.folderTarget(for: [.folder(id: "home")]))
            let gate = TrashMoveGate()
            defer { gate.open() }
            f.engine.holdNextEditorSnapshot(at: gate)
            let move = try #require(f.menu.perform(.move(home), on: selected))
            try await gate.waitUntilEntered()
            if destinationChanged {
                f.engine.storedFolders[1].name = "Replacement"
                _ = try await f.store.sync()
            } else {
                f.engine.storedItems[1].reprompt = 1
                try f.store.reloadItemsFromSharedStorage()
            }
            gate.open()
            await move.value
            #expect(f.engine.storedItems[0].folderId == "home")
            #expect(f.engine.storedItems[1].folderId == "work")
            #expect(f.menu.perform(.move(home), on: selected) == nil)
        }
    }

    @Test(arguments: [false, true])
    func creatingAFolderDoesNotAuthorizeMovingReplacedItems(_ dismissed: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b"])
        f.menu.newFolder(moving: try f.target())
        let form = try #require(f.menu.folderForm)
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let submit = try #require(f.menu.submit(form, name: "Project"))
        try await gate.waitUntilEntered()
        if dismissed {
            f.model.searchQuery = "Charlie"
            f.menu.cancel(form)
        } else {
            f.engine.storedItems[1].reprompt = 1
            try f.store.reloadItemsFromSharedStorage()
        }
        gate.open()
        await submit.value
        #expect(f.engine.storedItems[0].folderId == "work")
        #expect(f.engine.storedItems[1].folderId == "work")
        #expect(f.engine.storedFolders.count == 3)
        #expect(f.menu.batchError?.contains("Folder created. 0 of 2") == true)
        #expect(f.menu.submit(form, name: "Project") == nil)
    }

    @Test
    func queuedFocusLossAndTaskCancellationStopDispatch() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "c"])
        let first = try f.target()
        let queued = try #require(f.menu.perform(.favorite(true), on: first))
        f.focused = false
        await queued.value
        #expect(f.engine.storedItems.filter(\.favorite).map(\.id) == ["b"])
        f.focused = true
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let second = try f.target()
        let started = try #require(f.menu.perform(.favorite(true), on: second))
        try await gate.waitUntilEntered()
        #expect(f.state.batchProgress?.total == 2)
        #expect(f.state.batchProgress?.index == 1)
        started.cancel()
        gate.open()
        await started.value
        #expect(f.state.batchProgress == nil)
        #expect(f.engine.storedItems.filter(\.favorite).map(\.id) == ["a", "b"])
        #expect(f.menu.batchError?.contains("1 of 2") == true)
        #expect(f.menu.perform(.favorite(true), on: second) == nil)
    }

    @Test(arguments: [false, true])
    func aSessionChangeDuringTheFirstWriteStopsTheRemainingBatch(_ switchAccount: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "c"])
        let target = try f.target()
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let task = try #require(f.menu.perform(.favorite(true), on: target))
        try await gate.waitUntilEntered()
        if switchAccount {
            try await f.signIn(email: "replacement@example.invalid")
        } else {
            try await f.store.lock()
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        }
        gate.open()
        await task.value
        #expect(f.engine.storedItems.filter(\.favorite).map(\.id) == ["a", "b"])
        #expect(f.menu.batchTarget() == nil)
        #expect(f.menu.batchError == nil)
        #expect(f.state.batchProgress == nil)
        #expect(f.selection.wrappedValue.isEmpty)
    }

    @Test(arguments: [false, true])
    func aPartialFailureRefreshesOnceReportsCountsAndNeverRetries(_ refreshFails: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.select(["a", "b", "c"])
        let prompt = try f.stageTrash()
        let calls = TrashMoveGate()
        calls.open()
        f.engine.trashMoveGate = calls
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let before = f.engine.syncCallCount
        let move = try #require(f.menu.confirm(prompt))
        try await gate.waitUntilEntered()
        f.engine.trashMoveFailure = .Network(message: "untrusted failure")
        if refreshFails { f.engine.nextEditorSnapshotFailure = .Storage(message: "untrusted failure") }
        gate.open()
        await move.value
        #expect(calls.enteredCount == 2)
        #expect(f.engine.syncCallCount == before + 1)
        #expect(f.store.deletedItems.map(\.id) == ["a"])
        let live = f.store.items.map(\.id)
        #expect(live.contains("b"))
        #expect(live.contains("c"))
        if refreshFails {
            #expect(f.menu.batchError == "1 of 3 changes confirmed. Sync the vault before trying again.")
        } else {
            #expect(f.menu.batchError == "1 of 3 changes confirmed. Check the vault before trying again.")
        }
        #expect(f.menu.confirm(prompt) == nil)
        #expect(f.model.selectedItemId == nil)
        #expect(!f.state.writing)
    }
}
