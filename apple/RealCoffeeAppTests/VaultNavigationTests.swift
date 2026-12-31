import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultNavigationTests {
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
                FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil),
            ]
            var protected = TestFixtures.login(id: "protected", name: "Protected")
            protected.reprompt = 1
            engine.storedItems = [
                TestFixtures.login(id: "a", name: "Alpha", folderId: "work"),
                TestFixtures.login(id: "b", name: "Bravo", folderId: "work"),
                TestFixtures.login(id: "c", name: "Charlie", favorite: true),
                protected,
            ]
            try await signIn()
            model.bindNavigation(to: store)
        }

        func signIn(email: String = "first@example.invalid") async throws {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: email, masterPassword: engine.expectedMasterPassword
            )
        }

        func select(_ ids: Set<String>) {
            menu.itemSelection(for: model.filteredItems(in: store)).wrappedValue = ids
        }

        func approve() async throws {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = engine.expectedMasterPassword
            let approved = await model.submitRepromptPassword(for: item, store: store)
            try #require(approved)
        }

        func cleanup() {
            harness.cleanup()
        }
    }

    @Test
    func sidebarWatchtowerAndGoToRoundTripAcrossTwoSteps() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let model = f.model
        let menu = f.menu
        model.selectedFolderId = "work"
        for query in ["A", "Al", "Alp", "  Alpha "] {
            menu.searchBinding.wrappedValue = query
        }
        f.select(["a"])
        #expect(!menu.canNavigate(.back))
        #expect(!menu.canNavigate(.forward))
        let oldSidebar = menu.sidebarSelection
        oldSidebar.wrappedValue = .watchtower
        #expect(model.selectedSection == .watchtower)
        #expect(model.searchQuery.isEmpty)
        #expect(model.selectedFolderId == nil)
        let jump = menu.watchtowerAction(for: "c")
        jump()
        #expect(model.selectedSection == .allItems)
        #expect(menu.visibleDetail?.id == "c")
        #expect(!menu.canNavigate(.forward))
        menu.navigate(.back)
        #expect(model.selectedSection == .watchtower)
        #expect(model.selectedItemId == nil)
        jump()
        oldSidebar.wrappedValue = .trash
        #expect(model.selectedSection == .watchtower)
        menu.navigate(.back)
        #expect(model.selectedSection == .allItems)
        #expect(model.selectedFolderId == "work")
        #expect(model.searchQuery == "  Alpha ")
        #expect(menu.visibleDetail?.id == "a")
        #expect(!menu.canNavigate(.back))
        menu.navigate(.forward)
        #expect(model.selectedSection == .watchtower)
        menu.navigate(.forward)
        #expect(menu.visibleDetail?.id == "c")
        menu.navigate(.back)
        menu.go(to: .folder(id: "work"))
        #expect(!menu.canNavigate(.forward))
        menu.navigate(.back)
        #expect(model.selectedSection == .watchtower)
    }

    @Test
    func editsDiscardForwardWithoutRecordingEachKeystrokeOrRow() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        menu.go(to: .folder(id: "work"))
        f.select(["a"])
        f.select(["b"])
        menu.go(to: .trash)
        menu.navigate(.back)
        #expect(menu.visibleDetail?.id == "b")
        let query = menu.searchBinding
        query.wrappedValue = "B"
        query.wrappedValue = "Bravo"
        #expect(!menu.canNavigate(.forward))
        menu.navigate(.back)
        #expect(f.model.selectedSection == .allItems)
        #expect(!menu.canNavigate(.back))
        query.wrappedValue = "stale"
        #expect(f.model.searchQuery.isEmpty)
        menu.navigate(.forward)
        #expect(f.model.searchQuery == "Bravo")
        #expect(menu.visibleDetail?.id == "b")
        menu.navigate(.back)
        f.select(["c"])
        #expect(!menu.canNavigate(.forward))
        menu.go(to: .trash)
        menu.go(to: .trash)
        menu.navigate(.back)
        #expect(menu.visibleDetail?.id == "c")
        #expect(!menu.canNavigate(.back))
    }

    @Test
    func staleFoldersItemsAndFindingCallbacksAreSkipped() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        menu.go(to: .folder(id: "work"))
        f.select(["a"])
        menu.go(to: .watchtower)
        let jump = menu.watchtowerAction(for: "a")
        jump()
        menu.go(to: .trash)
        f.engine.storedFolders.removeAll()
        f.engine.storedItems[0].deletedDate = "2026-12-20T00:00:00Z"
        _ = try await f.store.sync()
        menu.navigate(.back)
        #expect(f.model.selectedSection == .watchtower)
        let stale = menu.watchtowerAction(for: "b")
        f.engine.storedItems[1].name = "Replacement"
        _ = try await f.store.sync()
        stale()
        menu.watchtowerAction(for: "a")()
        menu.watchtowerAction(for: "missing")()
        #expect(f.model.selectedSection == .watchtower)
        menu.navigate(.back)
        #expect(f.model.selectedSection == .allItems)
        #expect(f.model.selectedItemId == nil)
        #expect(!menu.canNavigate(.back))
        menu.navigate(.forward)
        menu.navigate(.forward)
        #expect(f.model.selectedSection == .trash)
        #expect(!menu.canNavigate(.forward))
    }

    @Test
    func reinstatedItemIDsAndRemovedFolderFiltersCannotReviveOldDestinations() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.model.selectedFolderId = "work"
        menu.go(to: .logins)
        f.select(["c"])
        menu.go(to: .watchtower)
        let removed = f.engine.storedItems.remove(at: 2)
        try f.store.reloadItemsFromSharedStorage()
        f.engine.storedItems.insert(removed, at: 2)
        f.engine.storedFolders.removeAll()
        _ = try await f.store.sync()
        #expect(!menu.canNavigate(.back))
        menu.navigate(.back)
        #expect(f.model.selectedSection == .watchtower)
        #expect(menu.visibleDetail == nil)
    }

    @Test
    func creatingAFolderNavigatesOnceAndRemovingItDisablesForward() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.select(["a"])
        let original = try #require(menu.target(id: "a"))
        menu.newFolder()
        let form = try #require(menu.folderForm)
        let creation = try #require(menu.submit(form, name: "Project"))
        await creation.value
        let folder = try #require(menu.selectedFolder)
        #expect(folder.choice.title == "Project")
        menu.navigate(.back)
        #expect(!menu.canNavigate(.back))
        #expect(menu.canNavigate(.forward))
        #expect(menu.visibleDetail?.id == "a")
        #expect(!menu.canUse(original))
        #expect(!folder.isCurrent(in: f.store, model: f.model))
        f.engine.storedFolders.removeAll { $0.id == folder.choice.id }
        _ = try await f.store.sync()
        #expect(!menu.canNavigate(.forward))
        menu.navigate(.forward)
        #expect(menu.visibleDetail?.id == "a")
    }

    @Test(arguments: [false, true])
    func returningToAnEnvironmentRechecksMembershipAndRetiresSourceImportAndExport(_ sameSection: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        var item = TestFixtures.secureNote(id: "env", name: "Journal", notes: "MODE=test", folderId: "work")
        item.reprompt = 1
        f.engine.storedItems = [item]
        try f.store.reloadItemsFromSharedStorage()
        let menu = f.menu
        let model = f.model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 160), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let importer = VaultImportResponder(menu: menu) { f.harness.pasteboard }
        defer { withExtendedLifetime(importer) {} }
        f.state.marker.importer = importer
        window.contentView?.addSubview(f.state.marker)
        defer { f.state.marker.removeFromSuperview() }
        try #require(window.makeFirstResponder(nil))
        menu.sidebarSelection.wrappedValue = .environments
        let filter: String? = sameSection ? nil : "work"
        model.selectedFolderId = filter
        menu.searchBinding.wrappedValue = "Journal"
        f.select([item.id])
        try await f.approve()
        let old = try #require(menu.target(id: item.id))
        let access = try #require(VaultDetailAccess(store: f.store, model: model, id: item.id))
        let content = ItemNotesContent.make(for: access, store: f.store, model: model)
        guard case .environment(let note) = content else {
            Issue.record("Expected a verified environment")
            return
        }
        try #require(note.toggleSource())
        let sourceVisible = note.sourceText != nil
        try #require(sourceVisible)
        let export = try #require(note.beginExport())
        let pending = try #require(importer.begin())
        let copies = f.harness.pasteboard.changeCount
        let destination: VaultSidebarSection = sameSection ? .environments : .secureNotes
        menu.go(to: destination)
        #expect(model.searchQuery.isEmpty)
        f.select([item.id])
        try await f.approve()
        let other = try #require(menu.target(id: item.id))
        menu.navigate(.back)
        #expect(model.selectedSection == .environments)
        #expect(model.selectedFolderId == filter)
        #expect(model.searchQuery == "Journal")
        #expect(model.selectedItemId == item.id)
        #expect(menu.target(id: item.id)?.authorized == false)
        #expect(f.store.publishedNoteSubtitle(for: item.id) == nil)
        try await f.approve()
        pending.finish(Data("OTHER=test".utf8), from: .paste)
        let exported = try await export.finish(.OK, url: nil)
        let sourceHidden = note.sourceText == nil
        #expect(!exported)
        #expect(sourceHidden)
        #expect(!note.copy(.all))
        #expect(!menu.canUse(old))
        #expect(!menu.canUse(other))
        menu.perform(.duplicate, on: old)
        #expect(model.presentedEditorMode == nil)
        #expect(f.harness.pasteboard.changeCount == copies)
        menu.navigate(.forward)
        #expect(model.selectedSection == destination)
        #expect(menu.target(id: item.id)?.authorized == false)
    }

    @Test
    func aChangedEnvironmentCannotRejoinARecordedBatchOrAnInactiveWindow() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems = [
            TestFixtures.secureNote(id: "one", name: "First", notes: "MODE=test", folderId: "work"),
            TestFixtures.secureNote(id: "two", name: "Second", notes: "FLAG=test", folderId: "work"),
            TestFixtures.identity(id: "person", name: "Contact"),
        ]
        try f.store.reloadItemsFromSharedStorage()
        let menu = f.menu
        let model = f.model
        model.presentation.menuState = f.state
        let other = VaultMenuContext(store: f.store, model: model, state: VaultMenuState()) { true }
        menu.sidebarSelection.wrappedValue = .identities
        menu.searchBinding.wrappedValue = "Contact"
        #expect(!other.historyKeysAvailable)
        #expect(other.searchBinding.wrappedValue.isEmpty)
        f.select(["person"])
        let contact = try #require(menu.target(id: "person"))
        menu.go(to: .environments)
        model.selectedFolderId = "work"
        f.select(["one", "two"])
        let old = try #require(menu.batchTarget())
        menu.go(to: .watchtower)
        other.navigate(.back)
        other.sidebarSelection.wrappedValue = .identities
        other.searchBinding.wrappedValue = "Contact"
        #expect(model.selectedSection == .watchtower)
        #expect(model.searchQuery.isEmpty)
        menu.navigate(.back)
        #expect(model.listSelection.ids == ["one", "two"])
        #expect(menu.batchTarget()?.count == 2)
        #expect(menu.perform(.favorite(true), on: old) == nil)
        menu.navigate(.forward)
        f.engine.storedItems[0].notes = "Plain text"
        try f.store.reloadItemsFromSharedStorage()
        f.engine.storedItems[0].notes = "MODE=test"
        try f.store.reloadItemsFromSharedStorage()
        menu.navigate(.back)
        #expect(model.selectedSection == .identities)
        #expect(model.searchQuery == "Contact")
        #expect(model.selectedItemId == "person")
        #expect(!menu.canUse(contact))
        #expect(menu.batchTarget() == nil)
    }

    @Test
    func refreshWithinOneVisitKeepsOnlyTheCurrentApproval() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.menu.go(to: .logins)
        f.select(["protected"])
        try await f.approve()
        let original = try #require(f.menu.target(id: "protected"))
        f.engine.storedItems[3].favorite.toggle()
        _ = try await f.store.sync()
        #expect(f.menu.target(id: "protected")?.authorized == true)
        #expect(!f.menu.copy(.password, on: original))
        f.menu.navigate(.back)
        f.menu.navigate(.forward)
        #expect(f.menu.target(id: "protected")?.authorized == false)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func returningToTheSameSelectionRequiresFreshAuthorityAndActions() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        let model = f.model
        f.select(["protected"])
        try await f.approve()
        let original = try #require(menu.target(id: "protected"))
        menu.perform(.reveal, on: original)
        #expect(menu.primaryVisible(on: original))
        menu.go(to: .logins)
        f.select(["protected"])
        try await f.approve()
        let access = try #require(VaultDetailAccess(store: f.store, model: model, id: "protected"))
        let field = try #require(menu.fieldCopy(.password, access: access))
        let large = try #require(access.largeTypeAction("password"))
        let second = try #require(menu.target(id: "protected"))
        menu.perform(.reveal, on: second)
        #expect(menu.primaryVisible(on: second))
        f.state.copyNotice = .init(field: .password)
        model.repromptPassword = UUID().uuidString
        let before = f.harness.pasteboard.changeCount
        menu.navigate(.back)
        #expect(model.selectedItemId == "protected")
        #expect(model.presentation.primary == nil)
        #expect(model.repromptPassword.isEmpty)
        #expect(f.state.copyNotice == nil)
        #expect(!access.isCurrent)
        #expect(menu.target(id: "protected")?.authorized == false)
        try await f.approve()
        field.perform()
        large()
        for target in [original, second] {
            #expect(!menu.copy(.password, on: target))
            menu.perform(.reveal, on: target)
            menu.perform(.trash, on: target)
        }
        #expect(model.largeTypePage(store: f.store) == nil)
        #expect(model.presentation.primary == nil)
        #expect(f.state.pending == nil)
        #expect(f.harness.pasteboard.changeCount == before)
        menu.navigate(.forward)
        #expect(model.selectedItemId == "protected")
        #expect(menu.target(id: "protected")?.authorized == false)
    }

    @Test
    func multipleSelectionRestoresOnlyAsACompleteCurrentSet() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.select(["a", "b"])
        let original = try #require(menu.batchTarget())
        let rows = menu.itemSelection(for: f.store.items)
        menu.go(to: .watchtower)
        menu.navigate(.back)
        rows.wrappedValue = ["c"]
        #expect(f.model.listSelection.ids == ["a", "b"])
        #expect(menu.visibleDetail == nil)
        #expect(menu.target(id: "a") == nil)
        #expect(menu.perform(.favorite(true), on: original) == nil)
        #expect(menu.batchTarget()?.count == 2)
        menu.navigate(.forward)
        f.engine.storedItems[0].name = "Updated"
        _ = try await f.store.sync()
        #expect(!menu.canNavigate(.back))
        menu.navigate(.back)
        #expect(f.model.selectedSection == .watchtower)
        #expect(f.model.listSelection.ids.isEmpty)
    }

    @Test
    func batchFavoritesRefreshVersionsWithoutDiscardingForwardHistory() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.select(["a", "b"])
        let original = try #require(menu.batchTarget())
        menu.go(to: .watchtower)
        menu.navigate(.back)
        try #require(menu.canNavigate(.forward))
        #expect(menu.perform(.favorite(true), on: original) == nil)
        let rows = menu.itemSelection(for: f.store.items)
        let target = try #require(menu.batchTarget())
        let before = target.changes(for: .favorite(true))
        try #require(before.count == 2)
        let write = try #require(menu.perform(.favorite(true), on: target))
        await write.value
        #expect(menu.batchError == nil)
        let refreshed = try #require(menu.batchTarget())
        let after = refreshed.changes(for: .favorite(false))
        #expect(after.map(\.itemId) == ["a", "b"])
        #expect(Set(before).isDisjoint(with: after))
        #expect(menu.perform(.favorite(true), on: target) == nil)
        rows.wrappedValue = ["c"]
        #expect(f.model.listSelection == .multiple(after))
        #expect(!menu.canNavigate(.back))
        #expect(menu.canNavigate(.forward))
        menu.navigate(.forward)
        #expect(f.model.selectedSection == .watchtower)
        #expect(!menu.canNavigate(.forward))
        #expect(menu.canNavigate(.back))
        menu.navigate(.back)
        #expect(f.model.selectedSection == .allItems)
        #expect(f.model.listSelection == .multiple(after))
        #expect(menu.perform(.favorite(false), on: refreshed) == nil)
        #expect(menu.canNavigate(.forward))
        f.select(["a", "c"])
        #expect(f.model.listSelection.ids == ["a", "c"])
        #expect(!menu.canNavigate(.forward))
    }

    @Test
    func byteDifferentRowIDsDiscardForwardHistory() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.engine.storedItems[1] = TestFixtures.login(id: "é", name: "Unicode")
        try f.store.reloadItemsFromSharedStorage()
        f.select(["a", "é"])
        menu.go(to: .watchtower)
        menu.navigate(.back)
        try #require(menu.batchTarget()?.count == 2)
        f.engine.storedItems[1] = TestFixtures.login(id: "e\u{301}", name: "Unicode")
        try f.store.reloadItemsFromSharedStorage()
        let first = try #require(f.store.itemVersion(for: "a"))
        let replacement = try #require(f.store.itemVersion(for: "e\u{301}"))
        try #require(menu.canNavigate(.forward))
        f.model.selectRows([first, replacement], in: f.store)
        #expect(f.model.listSelection == .multiple([first, replacement]))
        #expect(!menu.canNavigate(.forward))
    }

    @Test(arguments: [false, true])
    func interruptedBatchCannotRestoreHistoryInANewSession(_ switchAccount: Bool) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.select(["a", "b"])
        menu.go(to: .watchtower)
        menu.navigate(.back)
        try #require(menu.canNavigate(.forward))
        let target = try #require(menu.batchTarget())
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let write = try #require(menu.perform(.favorite(true), on: target))
        try await gate.waitUntilEntered()
        if switchAccount {
            try await f.signIn(email: "replacement@example.invalid")
        } else {
            try await f.store.lock()
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        }
        f.model.bindNavigation(to: f.store)
        gate.open()
        await write.value
        #expect(f.model.listSelection.ids.isEmpty)
        #expect(f.menu.batchTarget() == nil)
        #expect(!f.menu.canNavigate(.back))
        #expect(!f.menu.canNavigate(.forward))
    }

    @Test
    func synchronizationBlocksTraversalWithoutConsumingTheDestination() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.select(["a"])
        let target = try #require(menu.target(id: "a"))
        menu.go(to: .watchtower)
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let refresh = Task { try await f.store.sync() }
        try await gate.waitUntilEntered()
        #expect(!menu.canNavigate(.back))
        menu.navigate(.back)
        #expect(f.model.selectedSection == .watchtower)
        gate.open()
        _ = try await refresh.value
        #expect(menu.canNavigate(.back))
        menu.navigate(.back)
        #expect(menu.visibleDetail?.id == "a")
        #expect(!menu.copy(.password, on: target))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func lockDuringSyncInvalidatesThePendingScrollAndBothHistoryDirections() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        f.model.searchQuery = "Alpha"
        menu.go(to: .watchtower)
        menu.watchtowerAction(for: "b")()
        menu.go(to: .trash)
        menu.navigate(.back)
        let viewport = f.model.navigation.viewport
        try #require(viewport.pending?.rowID == "b")
        let target = try #require(menu.target(id: "b"))
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.holdNextEditorSnapshot(at: gate)
        let refresh = Task { try await f.store.sync() }
        try await gate.waitUntilEntered()
        #expect(viewport.pending == nil)
        try await f.store.lock()
        gate.open()
        _ = try await refresh.value
        try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        f.model.bindNavigation(to: f.store)
        menu.navigate(.back)
        #expect(!f.menu.canNavigate(.back))
        #expect(!f.menu.canNavigate(.forward))
        #expect(f.model.selectedItemId == nil)
        #expect(f.model.searchQuery.isEmpty)
        #expect(!menu.copy(.password, on: target))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func emptyVaultForgetsSearchAsSoonAsAnotherSessionStarts() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems.removeAll()
        _ = try await f.store.sync()
        let model = VaultSplitViewModel()
        model.bindNavigation(to: f.store)
        let menu = VaultMenuContext(store: f.store, model: model, state: VaultMenuState()) { true }
        menu.go(to: .trash)
        menu.searchBinding.wrappedValue = "sample"
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.sessionTransitionGate = gate
        let bootstrap = Task { try await f.store.bootstrap() }
        try await gate.waitUntilEntered()
        #expect(model.searchQuery.isEmpty)
        #expect(model.selectedSection == .allItems)
        #expect(!menu.canNavigate(.back))
        gate.open()
        try await bootstrap.value
        model.bindNavigation(to: f.store)
        #expect(!model.navigation.canMove(.back, model: model, in: f.store))
    }

    @Test
    func anAccountChangeCannotExposeThePreviousListWhenTheSidebarResets() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let model = f.model
        let menu = f.menu
        menu.go(to: .logins)
        menu.searchBinding.wrappedValue = "Alpha"
        f.select(["a"])
        let previous = try #require(menu.target(id: "a"))
        let oldInput = menu.searchBinding
        f.engine.storedItems = [TestFixtures.identity(id: "a", name: "Contact")]
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.sessionTransitionGate = gate
        let signIn = Task { try await f.signIn(email: "replacement@example.invalid") }
        try await gate.waitUntilEntered()
        #expect(model.selectedSection == .allItems)
        #expect(model.searchQuery.isEmpty)
        #expect(model.filteredItems(in: f.store).isEmpty)
        #expect(model.selectedItemId == nil)
        gate.open()
        try await signIn.value
        model.bindNavigation(to: f.store)
        f.menu.searchBinding.wrappedValue = "Contact"
        #expect(oldInput.wrappedValue.isEmpty)
        #expect(model.filteredItems(in: f.store).map(\.id) == ["a"])
        f.select(["a"])
        #expect(!f.menu.canUse(previous))
        #expect(!f.menu.canNavigate(.back))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    enum Boundary: CaseIterable, Sendable {
        case lock, signOut, signIn, bootstrap, store
    }

    @Test(arguments: Boundary.allCases)
    func aSessionBoundaryDropsQueriesHistoryAndDelayedInput(_ boundary: Boundary) async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let model = f.model
        let menu = f.menu
        model.searchQuery = "Alpha"
        f.select(["a"])
        let copy = try #require(menu.target(id: "a"))
        menu.go(to: .watchtower)
        menu.navigate(.back)
        let oldSearch = menu.searchBinding
        let oldSelection = menu.sidebarSelection
        let replacement = try await Fixture()
        defer { replacement.cleanup() }
        switch boundary {
        case .lock:
            try await f.store.lock()
            #expect(model.searchQuery.isEmpty)
            try await f.store.unlockWithPassword(f.engine.expectedMasterPassword)
        case .signOut:
            try await f.store.signOut()
        case .signIn:
            try await f.signIn(email: "other@example.invalid")
        case .bootstrap:
            try await f.store.bootstrap()
        case .store:
            model.bindNavigation(to: replacement.store)
        }
        oldSearch.wrappedValue = "obsolete"
        oldSelection.wrappedValue = .trash
        menu.navigate(.forward)
        #expect(model.searchQuery.isEmpty)
        #expect(model.selectedItemId == nil)
        #expect(model.selectedSection == .allItems)
        #expect(!f.menu.canNavigate(.forward))
        #expect(!f.menu.canNavigate(.back))
        #expect(!menu.copy(.password, on: copy))
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func navigationIsBoundedAndSkipsIdenticalSteps() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        for index in 0..<(VaultNavigation.capacity + 5) {
            let section: VaultSidebarSection = index.isMultiple(of: 2) ? .trash : .watchtower
            menu.go(to: section)
            menu.go(to: section)
        }
        for _ in 0..<VaultNavigation.capacity {
            try #require(menu.canNavigate(.back))
            menu.navigate(.back)
        }
        #expect(!menu.canNavigate(.back))
        for _ in 0..<VaultNavigation.capacity {
            try #require(menu.canNavigate(.forward))
            menu.navigate(.forward)
        }
        #expect(!menu.canNavigate(.forward))
    }

    @MainActor
    private final class CommandTarget: NSObject {
        let menu: VaultMenuContext
        var event: NSEvent?
        var count = 0

        init(_ menu: VaultMenuContext) {
            self.menu = menu
        }

        @objc func performNavigation(_ sender: NSMenuItem) {
            guard let direction = sender.representedObject as? VaultHistoryDirection else { return }
            count += 1
            menu.navigate(direction, event: event)
        }
    }

    @Test
    func viewMenuAndBracketShortcutsUseTheSameFocusedCommand() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        menu.go(to: .watchtower)
        let commands = NSMenu(title: "View")
        commands.autoenablesItems = false
        let target = CommandTarget(menu)
        for direction in VaultHistoryDirection.allCases {
            #expect(direction.shortcut.modifiers == .command)
            let key = String(direction.shortcut.key.character)
            #expect(direction.keys == "⌘" + key)
            let command = commands.addItem(
                withTitle: direction.title, action: #selector(CommandTarget.performNavigation(_:)), keyEquivalent: key
            )
            command.keyEquivalentModifierMask = .command
            command.target = target
            command.representedObject = direction
            command.isEnabled = true
        }
        #expect(commands.items.map(\.title) == ["Back", "Forward"])
        #expect(commands.items.map(\.keyEquivalent) == ["[", "]"])
        for (index, key) in ["[", "]"].enumerated() {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
                keyCode: key == "[" ? 33 : 30
            ))
            target.event = event
            #expect(commands.performKeyEquivalent(with: event))
            #expect(target.count == index + 1)
            let section: VaultSidebarSection = index == 0 ? .allItems : .watchtower
            #expect(f.model.selectedSection == section)
        }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(f.state.marker)
        let copy = VaultCopyResponder()
        copy.context = menu
        copy.attach(to: window)
        defer { copy.attach(to: nil) }
        let text = NSTextView(frame: content.bounds)
        content.addSubview(text)
        text.string = "sample"
        try #require(window.makeFirstResponder(nil))
        let focusRevision = f.state.focusRevision
        try #require(window.makeFirstResponder(text))
        #expect(f.state.focusRevision != focusRevision)
        #expect(!menu.canNavigate(.back))
        menu.navigate(.back)
        text.isEditable = false
        text.isSelectable = true
        text.setSelectedRange(NSRange(location: 0, length: 2))
        menu.navigate(.back)
        #expect(text.selectedRange().length == 2)
        try #require(window.makeFirstResponder(nil))
        f.model.presentedEditorMode = .create(.login)
        menu.navigate(.back)
        f.model.presentedEditorMode = nil
        f.model.isGeneratorPresented = true
        menu.navigate(.back)
        f.model.isGeneratorPresented = false
        menu.newFolder()
        let form = try #require(menu.folderForm)
        menu.navigate(.back)
        menu.cancel(form)
        f.state.writing = true
        menu.navigate(.back)
        f.state.writing = false
        f.focused = false
        menu.navigate(.back)
        f.focused = true
        #expect(f.model.selectedSection == .watchtower)
        menu.navigate(.back)
        #expect(f.model.selectedSection == .allItems)
    }

    @Test
    func pendingApprovalAndQuickAccessHandoffsOwnTheirFocus() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        menu.go(to: .logins)
        f.select(["protected"])
        let gate = TrashMoveGate()
        defer { gate.open() }
        f.engine.repromptGate = gate
        let item = try #require(f.model.selectedItem(in: f.store))
        f.model.repromptPassword = f.engine.expectedMasterPassword
        let verification = Task { await f.model.submitRepromptPassword(for: item, store: f.store) }
        try await gate.waitUntilEntered()
        menu.navigate(.back)
        #expect(f.model.selectedSection == .logins)
        gate.open()
        let approved = await verification.value
        try #require(approved)
        let target = try #require(menu.target(id: "protected"))
        menu.perform(.trash, on: target)
        let request = try #require(f.state.pending)
        menu.navigate(.back)
        #expect(f.state.pending == request)
        menu.cancel(request)
        let source = VaultWindowTarget(store: f.store, model: f.model, version: f.store.itemVersion(for: "a"))
        let handoff = VaultPresentationState.Handoff(destination: .window(.openInMainWindow, source))
        f.model.presentation.handoff = handoff
        menu.navigate(.back)
        #expect(f.model.presentation.handoff == handoff)
        menu.finishHandoff(handoff)
        #expect(menu.visibleDetail?.id == "a")
        #expect(f.model.presentation.handoff == nil)
        menu.navigate(.back)
        #expect(menu.visibleDetail?.id == "protected")
        #expect(menu.target(id: "protected")?.authorized == false)
        #expect(!menu.copy(.password, on: target))
        #expect(menu.confirm(request) == nil)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func aQuickAccessJumpCannotReuseTheApprovalForThePreviousView() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.menu.go(to: .logins)
        f.select(["protected"])
        try await f.approve()
        let original = try #require(f.menu.target(id: "protected"))
        f.model.openItemFromQuickAccess(id: original.id, in: f.store)
        #expect(f.model.selectedSection == .allItems)
        #expect(f.menu.visibleDetail?.id == original.id)
        #expect(f.menu.target(id: original.id)?.authorized == false)
        #expect(!f.menu.copy(.password, on: original))
        f.menu.navigate(.back)
        #expect(f.model.selectedSection == .logins)
        #expect(f.menu.target(id: original.id)?.authorized == false)
        try await f.store.lock()
        f.model.openItemFromQuickAccess(id: original.id, in: f.store)
        #expect(f.model.selectedItemId == nil)
        #expect(f.harness.pasteboard.string(forType: .string) == nil)
    }

    @MainActor
    private final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 60 }

        func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
            row
        }
    }

    private func finishLayout() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func mountedScroller(_ viewport: VaultViewport, in host: NSView) async throws -> NSScrollView {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            if viewport.pending == nil, let scroll = viewport.scrollView, let document = scroll.documentView,
               document.bounds.height > scroll.contentView.bounds.height, !scroll.contentView.bounds.isEmpty {
                return scroll
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw POSIXError(.ETIMEDOUT)
    }

    @Test
    func mountedVaultListAndWatchtowerUseTheCorrectScrollers() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        f.engine.storedItems = (0..<40).map { TestFixtures.login(id: "row-\($0)", name: "Login \($0)") }
        _ = try await f.store.sync()
        let model = f.model
        f.select(["row-0", "row-1"])
        let host = NSHostingView(rootView: MainVaultView(store: f.store, splitViewModel: model)
            .frame(width: 1000, height: 600))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: .titled,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        var menu: VaultMenuContext {
            let state = model.presentation.menuState ?? f.state
            return VaultMenuContext(store: f.store, model: model, state: state) { true }
        }
        let list = try await mountedScroller(model.navigation.viewport, in: host)
        #expect(model.listSelection.ids == ["row-0", "row-1"])
        list.contentView.scroll(to: NSPoint(x: 0, y: 480))
        let anchor = try #require(model.navigation.viewport.position?.rowID)
        #expect(list.contentView.bounds.minY > 0)
        menu.go(to: .watchtower)
        let audit = try await mountedScroller(model.navigation.viewport, in: host)
        #expect(audit !== list)
        audit.contentView.scroll(to: NSPoint(x: 0, y: 280))
        let auditY = audit.contentView.bounds.minY
        #expect(auditY > 0)
        menu.watchtowerAction(for: "row-21")()
        _ = try await mountedScroller(model.navigation.viewport, in: host)
        #expect(model.selectedItemId == "row-21")
        try #require(window.makeFirstResponder(nil))
        menu.navigate(.back)
        let restored = try await mountedScroller(model.navigation.viewport, in: host)
        #expect(model.selectedSection == .watchtower)
        #expect(restored.contentView.bounds.minY == auditY)
        try #require(window.makeFirstResponder(nil))
        menu.navigate(.back)
        _ = try await mountedScroller(model.navigation.viewport, in: host)
        #expect(model.selectedSection == .allItems)
        #expect(model.listSelection.ids == ["row-0", "row-1"])
        #expect(model.navigation.viewport.position?.rowID == anchor)
        await finishLayout()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        #expect(model.navigation.viewport.position?.rowID == anchor)
        #expect(model.listSelection.ids == ["row-0", "row-1"])
    }

    @Test
    func listAndWatchtowerRestoreTheirActualClipViewsIndependentlyOfSelection() async throws {
        let f = try await Fixture()
        defer { f.cleanup() }
        let menu = f.menu
        let model = f.model
        f.engine.storedItems = (0..<60).map { TestFixtures.login(id: "row-\($0)", name: "Login \($0)") }
        _ = try await f.store.sync()
        let ids = model.filteredItems(in: f.store).map(\.id)
        let rows = Rows()
        defer { withExtendedLifetime(rows) {} }
        let frame = NSRect(x: 0, y: 0, width: 300, height: 180)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 180), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        let list = NSScrollView(frame: frame)
        content.addSubview(list)
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 1800))
        table.headerView = nil
        table.rowHeight = 30
        table.intercellSpacing = .zero
        table.addTableColumn(NSTableColumn(identifier: .init("item")))
        table.dataSource = rows
        list.documentView = table
        table.reloadData()
        let row = VaultScrollMarker.Anchor(frame: .zero)
        table.addSubview(row)
        let audit = NSScrollView(frame: frame.offsetBy(dx: 300, dy: 0))
        content.addSubview(audit)
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 1200))
        audit.documentView = document
        let report = VaultScrollMarker.Anchor(frame: .zero)
        document.addSubview(report)
        content.layoutSubtreeIfNeeded()
        f.select([ids[1]])
        row.connect(to: model.navigation.viewport, rows: ids)
        let originalY = table.rect(ofRow: 23).minY + 5
        list.contentView.scroll(to: NSPoint(x: 0, y: originalY))
        #expect(model.navigation.viewport.position?.rowID == ids[23])
        menu.go(to: .watchtower)
        report.connect(to: model.navigation.viewport, rows: nil)
        audit.contentView.scroll(to: NSPoint(x: 0, y: 364))
        menu.watchtowerAction(for: ids[31])()
        list.contentView.scroll(to: .zero)
        audit.contentView.scroll(to: .zero)
        menu.navigate(.back)
        report.connect(to: model.navigation.viewport, rows: nil)
        await finishLayout()
        #expect(audit.contentView.bounds.minY == 364)
        menu.navigate(.back)
        row.connect(to: model.navigation.viewport, rows: ids)
        await finishLayout()
        #expect(model.selectedItemId == ids[1])
        #expect(list.contentView.bounds.minY == originalY)
        #expect(model.navigation.viewport.position?.rowID == ids[23])
        menu.navigate(.forward)
        menu.navigate(.back)
        let reordered = Array(ids.reversed())
        row.connect(to: model.navigation.viewport, rows: reordered)
        await finishLayout()
        let newIndex = try #require(reordered.firstIndex(of: ids[23]))
        let reorderedY = table.rect(ofRow: newIndex).minY + 5
        #expect(list.contentView.bounds.minY == reorderedY)
        #expect(model.navigation.viewport.position?.rowID == ids[23])
        menu.navigate(.forward)
        menu.navigate(.forward)
        #expect(model.selectedItemId == ids[31])
        let delayed = model.navigation.viewport
        row.connect(to: delayed, rows: ids)
        model.searchQuery = "another"
        await finishLayout()
        #expect(delayed.pending == nil)
        #expect(list.contentView.bounds.minY == reorderedY)
        menu.navigate(.back)
        let pending = model.navigation.viewport
        try #require(pending.pending != nil)
        try await f.store.lock()
        report.connect(to: pending, rows: nil)
        #expect(pending.pending == nil)
        #expect(model.searchQuery.isEmpty)
    }
}
