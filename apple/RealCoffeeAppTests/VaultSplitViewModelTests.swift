import AppKit
import Foundation
import RealCoffeeKit
import Testing
import UniformTypeIdentifiers
@testable import RealCoffee

final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func fire() {
        lock.lock()
        defer { lock.unlock() }
        value = true
    }
}

@Suite
struct VaultSplitViewModelTests {
    @Test
    @MainActor
    func changingSelectionAdvancesTheDetailRevealEpochSoRevealedSecretsReset() {
        let viewModel = VaultSplitViewModel()
        let initial = viewModel.detailRevealEpoch

        viewModel.selectedItemId = "login-1"
        #expect(viewModel.detailRevealEpoch == initial + 1)

        viewModel.selectedItemId = "login-1"
        #expect(viewModel.detailRevealEpoch == initial + 1)

        viewModel.selectedItemId = "login-2"
        #expect(viewModel.detailRevealEpoch == initial + 2)

        viewModel.selectedItemId = nil
        #expect(viewModel.detailRevealEpoch == initial + 3)
    }

    private func isolatedDefaults() -> (UserDefaults, String) {
        let name = "io.damao.realcoffee.tests.sort.\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test
    @MainActor
    func emptyQueryFollowsTheChosenSortWhileSearchKeepsRelevanceOrder() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        harness.engine.storedItems = [
            TestFixtures.login(id: "z", name: "Zebra bank"),
            TestFixtures.login(id: "b", name: "Bank"),
            TestFixtures.login(id: "m", name: "Mango"),
            TestFixtures.login(id: "t", name: "Old", deletedDate: "2026-12-01T00:00:00Z"),
            TestFixtures.login(id: "u", name: "Ancient", deletedDate: "2026-12-01T00:00:00Z"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel(userDefaults: defaults)
        vm.selectedSection = .allItems
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "m", "z"])

        vm.itemListSort = VaultItemSort(key: .name, ascending: false)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["z", "m", "b"])

        vm.searchQuery = "bank"
        let relevance = harness.store.search(query: "bank", includeDeleted: false).map(\.item.id)
        #expect(relevance == ["b", "z"])
        #expect(vm.filteredItems(in: harness.store).map(\.id) == relevance)

        vm.searchQuery = ""
        vm.selectedSection = .trash
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["t", "u"])
        vm.itemListSort = VaultItemSort(key: .name, ascending: true)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["u", "t"])
    }

    @Test
    @MainActor
    func mostUsedDefaultRaisesCopiedItems() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        harness.engine.storedItems = [
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
            TestFixtures.login(id: "c", name: "Charlie"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel(userDefaults: defaults)
        vm.selectedSection = .allItems
        #expect(vm.itemListSort == VaultItemSort(key: .mostUsed, ascending: false))
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b", "c"])

        _ = harness.store.copySensitive("x", forItemId: "c")
        _ = harness.store.copySensitive("x", forItemId: "c")
        _ = harness.store.copySensitive("x", forItemId: "b")
        vm.refreshUsageSnapshot(in: harness.store)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["c", "b", "a"])

        vm.itemListSort = VaultItemSort(key: .mostUsed, ascending: true)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b", "c"])
    }

    @Test
    @MainActor
    func mostUsedCountsFillsRecordedAsUsage() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        harness.engine.storedItems = [
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
            TestFixtures.login(id: "c", name: "Charlie"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel(userDefaults: defaults)
        vm.selectedSection = .allItems
        harness.store.recordUsage(for: "c")
        harness.store.recordUsage(for: "c")
        harness.store.recordUsage(for: "b")
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["c", "b", "a"])
    }

    @Test
    @MainActor
    func selectingNameOnAFreshViewModelListsAToZAndTheOrderPickerStillReversesIt() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        harness.engine.storedItems = [
            TestFixtures.login(id: "z", name: "Zulu"),
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel(userDefaults: defaults)
        vm.selectedSection = .allItems
        vm.sortKeySelection = .name
        #expect(vm.itemListSort == VaultItemSort(key: .name, ascending: true))
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b", "z"])

        vm.itemListSort.ascending = false
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["z", "b", "a"])

        vm.sortKeySelection = .modified
        #expect(vm.itemListSort == VaultItemSort(key: .modified, ascending: false))
        #expect(VaultSplitViewModel(userDefaults: defaults).itemListSort == VaultItemSort(key: .modified, ascending: false))
    }

    @Test
    @MainActor
    func newViewModelOnTheSameDefaultsStartsWithTheSavedSort() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(VaultSplitViewModel(userDefaults: defaults).itemListSort == VaultItemSort(key: .mostUsed, ascending: false))

        let first = VaultSplitViewModel(userDefaults: defaults)
        first.itemListSort = VaultItemSort(key: .created, ascending: false)

        let second = VaultSplitViewModel(userDefaults: defaults)
        #expect(second.itemListSort == VaultItemSort(key: .created, ascending: false))
    }

    @Test
    @MainActor
    func undecodableSavedSortFallsBackToMostUsedDescending() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: VaultSplitViewModel.itemListSortKey)
        #expect(VaultSplitViewModel(userDefaults: defaults).itemListSort == VaultItemSort())

        defaults.set("oops", forKey: VaultSplitViewModel.itemListSortKey)
        #expect(VaultSplitViewModel(userDefaults: defaults).itemListSort == VaultItemSort())
    }

    @Test
    @MainActor
    func sidebarFilteringCoversCategoriesFoldersAndTrash() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let folder = FfiVaultFolder(
            id: "folder-cloud",
            name: "Cloud",
            creationDate: nil,
            revisionDate: nil
        )
        harness.engine.storedFolders = [folder]
        harness.engine.storedItems = [
            TestFixtures.login(
                id: "login-1",
                name: "GitHub",
                password: "password123",
                totp: nil,
                uri: "https://github.com",
                folderId: folder.id,
                favorite: true
            ),
            TestFixtures.secureNote(
                id: "secret-1",
                name: "OpenAI",
                notes: "Production",
                fields: [
                    FfiVaultField(name: "token", fieldType: .hidden, value: "sk-proj-1234567890", linkedId: nil),
                ],
                folderId: folder.id,
                favorite: true
            ),
            TestFixtures.secureNote(
                id: "note-1",
                name: "Meeting Notes",
                notes: "Agenda: Q1 planning"
            ),
            TestFixtures.card(id: "card-1", name: "Corporate Visa"),
            TestFixtures.identity(id: "id-1", name: "Alice Identity"),
            TestFixtures.login(
                id: "trash-1",
                name: "Old Account",
                deletedDate: "2026-12-01T00:00:00Z"
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()

        vm.selectedSection = .allItems
        #expect(vm.filteredItems(in: harness.store).map(\.id).count == 5)

        vm.selectedSection = .favorites
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-1", "secret-1"])

        vm.selectedSection = .logins
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["login-1"])

        vm.selectedSection = .cards
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["card-1"])

        vm.selectedSection = .identities
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["id-1"])

        vm.selectedSection = .secureNotes
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["secret-1", "note-1"])

        vm.selectedSection = .folder(id: "folder-cloud")
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-1", "secret-1"])

        vm.selectedSection = .trash
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["trash-1"])
    }

    private typealias EnvironmentFixture = EnvironmentImportTests.Fixture

    @MainActor
    private func saveEnvironmentDraft(_ fixture: EnvironmentFixture, named name: String) async throws -> String {
        let session = try fixture.session()
        session.draft.name = name
        let task = try #require(session.save())
        await task.value
        try #require(fixture.model.presentedEditorMode == nil)
        return try #require(fixture.model.selectedItemId)
    }

    @MainActor
    private func openEnvironment(_ fixture: EnvironmentFixture) -> EnvironmentNote? {
        let model = fixture.model
        let store = fixture.store
        guard let item = model.selectedItem(in: store) else { return nil }
        let access = VaultDetailAccess(store: store, model: model, item: item)
        let content = ItemNotesContent.make(for: access, store: store, model: model)
        guard case .environment(let note) = content else { return nil }
        return note
    }

    @Test
    @MainActor
    func environmentsGroupExistingSavedImportedAndSyncedNotesWithoutWrites() async throws {
        let old = TestFixtures.secureNote(
            id: "old", name: "Journal", notes: "MODE=one\nMODE=two", folderId: "home", favorite: true
        )
        var trashed = TestFixtures.secureNote(id: "trashed", name: "Trash", notes: "MODE=old")
        trashed.deletedDate = "2026-12-01T00:00:00Z"
        let bodies: [(String, String?)] = [
            ("missing", nil), ("empty", ""), ("blank", " \n"), ("comment", "# ONLY=comment"),
            ("ordinary", "prose"), ("mixed", "A=one\nprose"), ("broken", "A='open"),
        ]
        let ordinary = bodies.map { id, body in
            TestFixtures.secureNote(
                id: id, name: ".env", notes: body,
                fields: [FfiVaultField(name: "MODE", fieldType: .text, value: "KEY=one", linkedId: nil)]
            )
        }
        var others = [
            TestFixtures.login(id: "login", name: ".env"),
            TestFixtures.login(id: "api", name: ".env", isApiCredential: true),
            TestFixtures.sshKey(id: "ssh", name: ".env"),
            TestFixtures.identity(id: "identity", name: ".env"),
            TestFixtures.card(id: "card", name: ".env"),
        ]
        for index in others.indices { others[index].notes = "MODE=other" }
        let fixture = try await EnvironmentFixture(items: [old, trashed] + ordinary + others)
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let engine = fixture.harness.engine
        #expect(model.count(for: .environments, in: store) == 1)
        #expect(store.publishedNoteSubtitle(for: old.id) == "2 variables")
        #expect(store.publishedNoteSubtitle(for: "ordinary") == "prose")
        #expect(store.publishedNoteSubtitle(for: "mixed") == nil)

        fixture.menu.create(.secureNote)
        let draft = try #require(model.presentedEditorMode?.draft)
        draft.notes = "EMPTY="
        #expect(model.count(for: .environments, in: store) == 1)
        let manual = try await saveEnvironmentDraft(fixture, named: "Manual")
        #expect(store.publishedNoteSubtitle(for: manual) == "1 variable")
        try fixture.put("export HOST='example.invalid'")
        try #require(fixture.window.makeFirstResponder(nil))
        fixture.responder.paste(nil)
        let pasted = try await saveEnvironmentDraft(fixture, named: "Paste")
        let url = try fixture.directory().appendingPathComponent(".env.sample", isDirectory: false)
        try Data("URL=\"https://${HOST}/?id=1\"".utf8).write(to: url)
        let provider = NSItemProvider(item: url as NSURL, typeIdentifier: UTType.fileURL.identifier)
        try #require(VaultEnvironmentDrop(menu: fixture.menu).accept([provider]))
        let deadline = ContinuousClock.now + .seconds(5)
        while model.presentedEditorMode == nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let dropped = try await saveEnvironmentDraft(fixture, named: "Drop")
        #expect(engine.createdNewItems.count == 3)
        #expect(model.count(for: .environments, in: store) == 4)

        let synced = TestFixtures.secureNote(id: "synced", name: "Other client", notes: "SYNCED=yes")
        engine.storedItems.append(synced)
        try await store.sync()
        let before = engine.localChangeCount()
        let originals = engine.storedItems
        let environments = [old.id, manual, pasted, dropped, synced.id]
        let notes = environments + ordinary.map(\.id)
        let expected: [(VaultSidebarSection, [String])] = [
            (.environments, environments), (.secureNotes, notes), (.allItems, notes + others.map(\.id)),
            (.folder(id: "work"), [manual, pasted, dropped]), (.folder(id: "home"), [old.id]),
            (.favorites, [old.id]), (.trash, [trashed.id]),
        ]
        for (section, ids) in expected {
            fixture.menu.go(to: section)
            #expect(model.selectedSection == section)
            #expect(model.count(for: section, in: store) == ids.count)
            #expect(model.filteredItems(in: store).map(\.id).sorted() == ids.sorted())
        }
        let unchanged = originals == engine.storedItems
        #expect(unchanged)
        #expect(engine.localChangeCount() == before)
    }

    @Test
    @MainActor
    func environmentFiltersRespectSearchSortFoldersAndTheSelectedEmptyException() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: defaults)
        harness.engine.storedItems = [
            TestFixtures.secureNote(id: "é", name: "Alpha", notes: "ONE=first", folderId: "work"),
            TestFixtures.secureNote(id: "two", name: "Beta", notes: "TWO=second", folderId: "work"),
            TestFixtures.secureNote(id: "three", name: "Gamma", notes: "TWO=third", folderId: "home"),
        ]
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "fixture@example.invalid", masterPassword: UUID().uuidString
        )
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let categories = VaultDestination.categories
        let index = try #require(categories.firstIndex { $0.id == .secureNotes })
        let next = try #require(categories.dropFirst(index + 1).first)
        #expect(next.id == .environments)
        #expect(next.title == "Environments")
        menu.go(to: .environments)
        model.itemListSort = VaultItemSort(key: .name, ascending: false)
        #expect(model.filteredItems(in: store).map(\.id) == ["three", "two", "é"])
        #expect(menu.target(id: "e\u{301}") == nil)
        #expect(store.environmentMembership(for: "e\u{301}") == nil)
        model.selectedFolderId = "work"
        #expect(model.filteredItems(in: store).map(\.id) == ["two", "é"])
        model.searchQuery = "TWO"
        #expect(model.filteredItems(in: store).map(\.id) == ["two"])
        #expect(model.count(for: .environments, in: store) == 2)
        model.searchQuery = "second"
        #expect(model.filteredItems(in: store).isEmpty)
        model.selectedFolderId = "empty"
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.isSidebarSectionVisible(.environments, in: store))
        model.selectedSection = .allItems
        #expect(!model.isSidebarSectionVisible(.environments, in: store))
        menu.go(to: .environments)
        #expect(model.selectedSection == .allItems)
        menu.hideEmpty(false)
        #expect(model.isSidebarSectionVisible(.environments, in: store))
        menu.go(to: .environments)
        #expect(model.selectedFolderId == nil)
        #expect(model.searchQuery.isEmpty)
        #expect(model.count(for: .environments, in: store) == 3)
        menu.create()
        #expect(model.presentedEditorMode?.draft.folderId == nil)
        #expect(model.presentedEditorMode?.draft.cipherType == .secureNote)
    }

    @Test
    @MainActor
    func environmentEditsSyncTrashAndRestoreFollowTheSavedBody() async throws {
        let original = TestFixtures.secureNote(id: "note", name: "Journal", notes: "Ordinary text")
        let fixture = try await EnvironmentFixture(items: [original])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        fixture.menu.go(to: .secureNotes)
        model.selectedItemId = original.id
        try #require(model.beginEditing(original, store: store))
        model.presentedEditorMode?.draft.notes = "KEY=one"
        #expect(model.count(for: .environments, in: store) == 0)
        let id = try await saveEnvironmentDraft(fixture, named: original.name)
        #expect(id == original.id)
        fixture.menu.go(to: .environments)
        #expect(model.filteredItems(in: store).map(\.id) == [id])
        model.selectedItemId = id
        let detail = try #require(openEnvironment(fixture))
        #expect(detail.toggle(1))
        let change = ChangeFlag()
        let count = withObservationTracking {
            model.count(for: .environments, in: store)
        } onChange: {
            change.fire()
        }
        #expect(count == 1)
        fixture.harness.engine.storedItems[0].notes = "KEY=one\nBROKEN='open"
        try await store.sync()
        #expect(change.isSet)
        #expect(model.selectedItemId == nil)
        #expect(model.selectedItem(in: store) == nil)
        #expect(store.publishedNoteSubtitle(for: id) == nil)
        #expect(detail.rows.isEmpty)
        #expect(!detail.copy(.all))
        #expect(detail.beginExport() == nil)
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.filteredItems(in: store).isEmpty)
        #expect(model.isSidebarSectionVisible(.environments, in: store))

        fixture.harness.engine.storedItems[0].notes = "NEW=two"
        try await store.sync()
        #expect(model.selectedItemId == nil)
        #expect(model.filteredItems(in: store).map(\.id) == [id])
        model.selectedItemId = id
        let updated = try #require(openEnvironment(fixture))
        #expect(updated.rows.map(\.name) == ["NEW"])
        #expect(updated.rows.allSatisfy { $0.value == nil })
        await model.softDelete(id: id, store: store)
        #expect(model.selectedItemId == nil)
        #expect(updated.rows.isEmpty)
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.count(for: .trash, in: store) == 1)
        fixture.menu.go(to: .trash)
        await model.restore(id: id, store: store)
        fixture.menu.go(to: .environments)
        #expect(model.count(for: .environments, in: store) == 1)
        #expect(model.filteredItems(in: store).map(\.id) == [id])
        model.selectedItemId = id
        let restored = try #require(model.selectedItem(in: store))
        try #require(model.beginEditing(restored, store: store))
        let editor = try fixture.session()
        editor.draft.notes = "Ordinary again"
        #expect(model.count(for: .environments, in: store) == 1)
        let task = try #require(editor.save())
        await task.value
        #expect(model.presentedEditorMode == nil)
        #expect(model.selectedItemId == nil)
        #expect(model.selectedItem(in: store) == nil)
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.count(for: .secureNotes, in: store) == 1)
    }

    @Test
    @MainActor
    func leavingAndReturningToTheFilteredFolderDoesNotReopenAnApprovedEnvironment() async throws {
        var item = TestFixtures.secureNote(id: "note", name: "Journal", notes: "MODE=one", folderId: "work")
        item.reprompt = 1
        let fixture = try await EnvironmentFixture(items: [item])
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        fixture.menu.go(to: .environments)
        model.selectedFolderId = "work"
        model.selectedItemId = item.id
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        try #require(approved)
        item.favorite = true
        try await store.updateItem(item)
        let note = try #require(openEnvironment(fixture))
        #expect(note.toggle(1))
        item.folderId = "home"
        try await store.updateItem(item)
        #expect(model.count(for: .environments, in: store) == 0)
        item.folderId = "work"
        try await store.updateItem(item)
        #expect(model.filteredItems(in: store).map(\.id) == [item.id])
        #expect(model.selectedItemId == nil)
        #expect(note.rows.isEmpty)
        model.selectedItemId = item.id
        #expect(openEnvironment(fixture) == nil)
    }

    enum EnvironmentInterruption: CaseIterable, Sendable {
        case edit, undo, trash, restore, lock, unlock, signOut, replace
    }

    @Test(arguments: EnvironmentInterruption.allCases)
    @MainActor
    func delayedEnvironmentRefreshCannotReviveRowsSelectionsOrActions(_ change: EnvironmentInterruption) async throws {
        let item = TestFixtures.secureNote(id: "item", name: "Original", notes: "FIRST=one")
        let fixture = try await EnvironmentFixture(items: [item])
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        let engine = fixture.harness.engine
        fixture.menu.go(to: .environments)
        model.selectedItemId = item.id
        let note = try #require(openEnvironment(fixture))
        let target = try #require(fixture.menu.target(id: item.id))
        #expect(note.toggle(1))
        let before = fixture.board.changeCount
        let gate = TrashMoveGate()
        defer { gate.open() }
        engine.holdNextEditorSnapshot(at: gate)
        let refresh = Task { @MainActor in try await store.sync() }
        try await gate.waitUntilEntered()
        var expected: [String] = []
        switch change {
        case .edit, .undo:
            var invalid = item
            invalid.notes = "Ordinary"
            try await store.updateItem(invalid)
            if change == .undo {
                try await store.updateItem(item)
                expected = [item.id]
            }
        case .trash, .restore:
            try await store.softDeleteItem(id: item.id)
            if change == .restore {
                try await store.restoreItem(id: item.id)
                expected = [item.id]
            }
        case .lock, .unlock:
            try await store.lock()
            if change == .unlock {
                try await store.unlockWithPassword(engine.expectedMasterPassword)
                expected = [item.id]
            }
        case .signOut:
            try await store.signOut()
        case .replace:
            engine.storedItems = [TestFixtures.secureNote(id: item.id, name: "Other", notes: "NEXT=two\nNEXT=three")]
            let transition = TrashMoveGate()
            defer { transition.open() }
            engine.sessionTransitionGate = transition
            let signIn = Task { @MainActor in
                _ = try await store.signIn(
                    baseUrl: "https://vault.invalid", email: "other@example.invalid", masterPassword: UUID().uuidString
                )
            }
            try await transition.waitUntilEntered()
            #expect(model.count(for: .environments, in: store) == 0)
            #expect(model.filteredItems(in: store).isEmpty)
            #expect(model.selectedItemId == nil)
            #expect(store.publishedNoteSubtitle(for: item.id) == nil)
            #expect(note.rows.isEmpty)
            transition.open()
            try await signIn.value
            expected = [item.id]
        }
        gate.open()
        _ = try await refresh.value
        #expect(model.filteredItems(in: store).map(\.id) == expected)
        #expect(model.count(for: .environments, in: store) == expected.count)
        #expect(model.selectedItemId == nil)
        #expect(model.selectedItem(in: store) == nil)
        #expect(!fixture.menu.canUse(target))
        #expect(note.rows.isEmpty)
        #expect(!note.toggleSource())
        #expect(!note.copy(.all))
        #expect(note.beginExport() == nil)
        #expect(fixture.board.changeCount == before)
        if change == .replace {
            #expect(store.publishedNoteSubtitle(for: item.id) == "2 variables")
        }
        if !expected.isEmpty {
            model.selectedItemId = item.id
            let current = try #require(openEnvironment(fixture))
            #expect(current.rows.allSatisfy { $0.value == nil })
            #expect(note.rows.isEmpty)
        }
    }

    @Test
    @MainActor
    func protectedEnvironmentsKeepOnlyApprovalAcrossVerifiedMetadataChanges() async throws {
        var item = TestFixtures.secureNote(
            id: "protected", name: "Journal", notes: "# syntheticcomment\nPRIVATE_NAME=syntheticvalue", folderId: "work"
        )
        item.reprompt = 1
        let fixture = try await EnvironmentFixture(items: [item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        fixture.menu.go(to: .environments)
        #expect(model.count(for: .environments, in: store) == 1)
        for query in ["PRIVATE_NAME", "syntheticvalue", "syntheticcomment"] {
            model.searchQuery = query
            #expect(model.filteredItems(in: store).isEmpty)
        }
        model.searchQuery = "Journal"
        #expect(model.filteredItems(in: store).map(\.id) == [item.id])
        #expect(store.publishedNoteSubtitle(for: item.id) == nil)
        model.selectedItemId = item.id
        let before = fixture.board.changeCount
        #expect(!model.canEdit(item, store: store))
        #expect(!model.copySecret("denied", of: item, store: store))
        #expect(openEnvironment(fixture)?.beginExport() == nil)
        #expect(openEnvironment(fixture) == nil)
        #expect(fixture.board.changeCount == before)

        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let accepted = await model.submitRepromptPassword(for: item, store: store)
        try #require(accepted)
        for command in [VaultItemCommand.favorite, .move("home")] {
            let previous = try #require(openEnvironment(fixture))
            let target = try #require(fixture.menu.target(id: item.id))
            #expect(previous.canExport)
            let export = try #require(previous.beginExport())
            #expect(previous.rows.map(\.name) == ["PRIVATE_NAME"])
            #expect(previous.rows.allSatisfy { $0.value == nil })
            #expect(previous.toggle(2))
            let task = try #require(fixture.menu.perform(command, on: target))
            await task.value
            #expect(!fixture.menu.canUse(target))
            #expect(previous.rows.isEmpty)
            #expect(!previous.copy(.value(2)))
            #expect(previous.beginExport() == nil)
            let published = try await export.finish(.OK, url: nil)
            #expect(!published)
            #expect(model.selectedItemId == item.id)
            #expect(store.publishedNoteSubtitle(for: item.id) == nil)
        }
        let latest = try #require(openEnvironment(fixture))
        #expect(latest.rows.allSatisfy { $0.value == nil })
        #expect(latest.beginExport() != nil)
        #expect(fixture.board.changeCount == before)
        #expect(latest.copy(.value(2)))
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        model.searchQuery = "PRIVATE_NAME"
        #expect(model.filteredItems(in: store).isEmpty)
        model.searchQuery = ""
        fixture.harness.engine.storedItems[0].notes = "OTHER=value"
        try await store.sync()
        #expect(model.selectedItemId == item.id)
        #expect(model.count(for: .environments, in: store) == 1)
        #expect(openEnvironment(fixture) == nil)
        #expect(!latest.copy(.all))
        #expect(!latest.canExport)
    }

    @Test
    @MainActor
    func anEnvironmentCannotInheritAnInFlightRepromptAfterTheBodyChanges() async throws {
        var item = TestFixtures.secureNote(id: "item", name: "Protected", notes: "MODE=one")
        item.reprompt = 1
        let fixture = try await EnvironmentFixture(items: [item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        fixture.menu.go(to: .environments)
        model.selectedItemId = item.id
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.repromptGate = gate
        let pending = Task { @MainActor in await model.submitRepromptPassword(for: item, store: store) }
        try await gate.waitUntilEntered()
        fixture.harness.engine.storedItems[0].notes = "MODE=two"
        try store.reloadItemsFromSharedStorage()
        gate.open()
        let accepted = await pending.value
        #expect(!accepted)
        #expect(model.filteredItems(in: store).map(\.id) == [item.id])
        #expect(model.count(for: .environments, in: store) == 1)
        #expect(store.publishedNoteSubtitle(for: item.id) == nil)
        #expect(openEnvironment(fixture) == nil)
    }

    @Test
    @MainActor
    func loginsExcludeApiCredentialsAndApiCredentialsSectionListsOnlyThem() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            TestFixtures.login(id: "login-1", name: "GitHub", favorite: true),
            TestFixtures.login(
                id: "api-1",
                name: "Stripe",
                fields: [FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)],
                isApiCredential: true
            ),
            TestFixtures.login(
                id: "api-trash",
                name: "Old Token",
                deletedDate: "2026-12-01T00:00:00Z",
                fields: [FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)],
                isApiCredential: true
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        vm.selectedSection = .logins
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["login-1"])
        #expect(vm.count(for: .logins, in: harness.store) == 1)

        vm.selectedSection = .apiCredentials
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["api-1"])
        #expect(vm.count(for: .apiCredentials, in: harness.store) == 1)

        vm.selectedSection = .allItems
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-1", "api-1"])

        vm.selectedSection = .favorites
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["login-1"])

        vm.selectedSection = .trash
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["api-trash"])

        vm.selectedSection = .allItems
        vm.searchQuery = "Stripe"
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["api-1"])
        vm.selectedSection = .logins
        #expect(vm.filteredItems(in: harness.store).isEmpty)
    }

    @Test
    @MainActor
    func sshKeysSectionListsOnlyLiveSshKeys() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            TestFixtures.sshKey(id: "ssh-1", name: "Deploy Key"),
            TestFixtures.login(id: "login-1", name: "GitHub"),
            TestFixtures.sshKey(id: "ssh-trash", name: "Old Key", deletedDate: "2026-12-01T00:00:00Z"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        vm.selectedSection = .sshKeys
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["ssh-1"])
        #expect(vm.count(for: .sshKeys, in: harness.store) == 1)
    }

    @Test
    @MainActor
    func searchAndWatchtowerNavigationSelectTargetItem() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            TestFixtures.login(
                id: "weak-login",
                name: "Legacy Portal",
                username: "alice",
                password: "password123",
                totp: nil,
                uri: "https://legacy.example"
            ),
            TestFixtures.login(
                id: "strong-login",
                name: "Main Bank",
                username: "alice",
                password: "V3ry!Str0ng#Unique$Password2026",
                totp: "GEZDGNBVGY3TQOJQ",
                uri: "https://bank.example"
            ),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        vm.selectedSection = .allItems
        vm.searchQuery = "bank"
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["strong-login"])

        vm.selectedSection = .watchtower
        vm.navigateToWatchtowerItem(id: "weak-login", in: harness.store)

        #expect(vm.selectedSection == .allItems)
        #expect(vm.searchQuery.isEmpty)
        #expect(vm.selectedItemId == "weak-login")
        #expect(vm.selectedItem(in: harness.store)?.id == "weak-login")
    }

    @Test
    @MainActor
    func openingAnItemFromQuickAccessOrWatchtowerClearsFolderAndSearch() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedFolders = [
            FfiVaultFolder(id: "folder-a", name: "A", creationDate: nil, revisionDate: nil),
            FfiVaultFolder(id: "folder-b", name: "B", creationDate: nil, revisionDate: nil),
        ]
        harness.engine.storedItems = [
            TestFixtures.login(id: "in-a", name: "Alpha Bank", folderId: "folder-a"),
            TestFixtures.login(id: "in-b", name: "Beta Bank", folderId: "folder-b"),
            TestFixtures.login(id: "loose", name: "Loose Bank"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let openers: [(VaultSplitViewModel, String) -> Void] = [
            { vm, id in vm.openItemFromQuickAccess(id: id, in: harness.store) },
            { vm, id in vm.navigateToWatchtowerItem(id: id, in: harness.store) },
        ]
        for open in openers {
            for target in ["in-a", "loose"] {
                let vm = VaultSplitViewModel()
                vm.selectedSection = .logins
                vm.selectedFolderId = "folder-b"
                vm.searchQuery = "alpha"

                open(vm, target)

                #expect(vm.selectedSection == .allItems)
                #expect(vm.selectedFolderId == nil)
                #expect(vm.searchQuery.isEmpty)
                #expect(vm.selectedItemId == target)
                #expect(vm.filteredItems(in: harness.store).map(\.id).contains(target))
            }
        }
    }

    @Test
    @MainActor
    func folderCreationAndTrashRestoreDeleteFlow() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            TestFixtures.login(id: "login-1", name: "GitHub", revisionDate: "2026-12-05T00:00:00Z"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        vm.newFolderName = "Engineering"
        await vm.createFolder(store: harness.store)
        #expect(harness.store.folders.map(\.name) == ["Engineering"])
        #expect(vm.newFolderName.isEmpty)

        vm.selectedItemId = "login-1"
        await vm.softDelete(id: "login-1", store: harness.store)
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.map(\.id) == ["login-1"])

        await vm.restore(id: "login-1", store: harness.store)
        #expect(harness.store.items.map(\.id) == ["login-1"])
        #expect(harness.store.deletedItems.isEmpty)

        await vm.deletePermanently(id: "login-1", store: harness.store)
        #expect(harness.store.items.map(\.id) == ["login-1"])
        #expect(harness.engine.trashEvents.isEmpty)
        await vm.softDelete(id: "login-1", store: harness.store)
        #expect(harness.store.deletedItems.map(\.id) == ["login-1"])
        await vm.deletePermanently(id: "login-1", store: harness.store)
        #expect(harness.engine.trashEvents == [.read("login-1"), .write("login-1")])
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.isEmpty)
    }

    @MainActor
    private func trashFixture() async throws -> (TestStoreHarness, VaultSplitViewModel, TrashMoveGate) {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
            TestFixtures.login(
                id: "t", name: "Trashed", revisionDate: "2026-12-01T00:00:00Z", deletedDate: "2026-12-01T00:00:00Z"
            ),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let gate = TrashMoveGate()
        harness.engine.trashMoveGate = gate
        return (harness, VaultSplitViewModel(), gate)
    }

    @Test
    @MainActor
    func requestingTrashOnlyStagesTheItemAndLeavesItInPlace() async throws {
        let (harness, vm, _) = try await trashFixture()
        defer { harness.cleanup() }
        let alpha = try #require(harness.store.items.first { $0.id == "a" })
        vm.selectedItemId = "a"
        vm.requestTrash(alpha, from: .detail, store: harness.store)
        #expect(vm.pendingTrash == PendingTrash(id: "a", name: "Alpha", origin: .detail))
        #expect(harness.store.items.map(\.id).sorted() == ["a", "b"])
        #expect(vm.selectedItemId == "a")
        #expect(harness.store.deletedItems.map(\.id) == ["t"])
    }

    @Test
    @MainActor
    func cancellingTrashLeavesTheItemInPlace() async throws {
        let (harness, vm, _) = try await trashFixture()
        defer { harness.cleanup() }
        let alpha = try #require(harness.store.items.first { $0.id == "a" })
        vm.selectedItemId = "a"
        vm.requestTrash(alpha, from: .list, store: harness.store)
        vm.cancelTrash()
        if let pending = vm.takePendingTrash() {
            await vm.softDelete(id: pending.id, store: harness.store)
        }
        #expect(vm.pendingTrash == nil)
        #expect(harness.store.items.map(\.id).sorted() == ["a", "b"])
        #expect(vm.selectedItemId == "a")
        #expect(harness.store.deletedItems.map(\.id) == ["t"])
    }

    @Test
    @MainActor
    func confirmingTrashMovesOnlyTheStagedItem() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        gate.open()
        let alpha = try #require(harness.store.items.first { $0.id == "a" })
        vm.selectedItemId = "a"
        vm.requestTrash(alpha, from: .detail, store: harness.store)
        if let pending = vm.takePendingTrash() {
            await vm.softDelete(id: pending.id, store: harness.store)
        }
        #expect(vm.pendingTrash == nil)
        #expect(harness.store.items.map(\.id) == ["b"])
        #expect(harness.store.deletedItems.map(\.id).sorted() == ["a", "t"])
        #expect(vm.selectedItemId == nil)
    }

    @Test
    @MainActor
    func aSecondRequestReplacesTheStagedItemSoOnlyTheLatestIsMoved() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        gate.open()
        let alpha = try #require(harness.store.items.first { $0.id == "a" })
        let bravo = try #require(harness.store.items.first { $0.id == "b" })
        vm.selectedItemId = alpha.id
        vm.requestTrash(alpha, from: .detail, store: harness.store)
        vm.requestTrash(bravo, from: .list, store: harness.store)
        #expect(vm.pendingTrash == PendingTrash(id: "b", name: "Bravo", origin: .list))
        if let pending = vm.takePendingTrash() {
            await vm.softDelete(id: pending.id, store: harness.store)
        }
        #expect(harness.store.items.map(\.id) == ["a"])
    }

    @Test
    @MainActor
    func confirmingTwiceMovesTheItemOnce() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        gate.open()
        let alpha = try #require(harness.store.items.first { $0.id == "a" })
        vm.selectedItemId = alpha.id
        vm.requestTrash(alpha, from: .detail, store: harness.store)
        let first = vm.takePendingTrash()
        let second = vm.takePendingTrash()
        #expect(first != nil)
        #expect(second == nil)
        if let first {
            await vm.softDelete(id: first.id, store: harness.store)
        }
        #expect(harness.store.items.map(\.id) == ["b"])
        #expect(harness.store.deletedItems.map(\.id).sorted() == ["a", "t"])
    }

    @Test
    @MainActor
    func softDeleteClearsTheSelectionBeforeTheStoreAnswers() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        vm.selectedItemId = "a"
        let task = Task { @MainActor in await vm.softDelete(id: "a", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == nil)
        gate.open()
        await task.value
        #expect(vm.selectedItemId == nil)
        #expect(vm.errorMessage == nil)
    }

    @Test
    @MainActor
    func deletePermanentlyClearsTheSelectionBeforeTheStoreAnswers() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        vm.selectedItemId = "t"
        let task = Task { @MainActor in await vm.deletePermanently(id: "t", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == nil)
        gate.open()
        await task.value
        #expect(vm.selectedItemId == nil)
        #expect(vm.errorMessage == nil)
    }

    @Test
    @MainActor
    func restoreSelectsTheItemBeforeTheStoreAnswers() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        vm.selectedItemId = "b"
        let task = Task { @MainActor in await vm.restore(id: "t", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == "t")
        gate.open()
        await task.value
        #expect(vm.selectedItemId == "t")
        #expect(vm.errorMessage == nil)
    }

    @Test
    @MainActor
    func removingAnItemThatIsNotSelectedLeavesTheSelectionAlone() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        vm.selectedItemId = "b"
        let softDelete = Task { @MainActor in await vm.softDelete(id: "a", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == "b")
        gate.open()
        await softDelete.value
        #expect(vm.selectedItemId == "b")
        await vm.deletePermanently(id: "t", store: harness.store)
        #expect(vm.selectedItemId == "b")
    }

    @Test
    @MainActor
    func failingSoftDeleteAndDeletePermanentlyPutTheSelectionBack() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        harness.engine.trashMoveFailure = FfiError.Network(message: "server unreachable")

        vm.selectedItemId = "a"
        let softDelete = Task { @MainActor in await vm.softDelete(id: "a", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == nil)
        gate.open()
        await softDelete.value
        #expect(vm.selectedItemId == "a")
        #expect(vm.errorMessage != nil)

        vm.errorMessage = nil
        vm.selectedItemId = "t"
        await vm.deletePermanently(id: "t", store: harness.store)
        #expect(vm.selectedItemId == "t")
        #expect(vm.errorMessage != nil)
    }

    @Test
    @MainActor
    func failingRestorePutsThePreviousSelectionBack() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        harness.engine.trashMoveFailure = FfiError.Network(message: "server unreachable")

        vm.selectedItemId = "b"
        let restore = Task { @MainActor in await vm.restore(id: "t", store: harness.store) }
        try await gate.waitUntilEntered()
        #expect(vm.selectedItemId == "t")
        gate.open()
        await restore.value
        #expect(vm.selectedItemId == "b")
        #expect(vm.errorMessage != nil)

        vm.errorMessage = nil
        vm.selectedItemId = nil
        await vm.restore(id: "t", store: harness.store)
        #expect(vm.selectedItemId == nil)
        #expect(vm.errorMessage != nil)
    }

    @Test
    @MainActor
    func aFailureDoesNotOverrideASelectionMadeWhileTheCallWasHeld() async throws {
        let (harness, vm, gate) = try await trashFixture()
        defer { harness.cleanup() }
        harness.engine.trashMoveFailure = FfiError.Network(message: "server unreachable")

        vm.selectedItemId = "a"
        let softDelete = Task { @MainActor in await vm.softDelete(id: "a", store: harness.store) }
        try await gate.waitUntilEntered()
        vm.selectedItemId = "b"
        gate.open()
        await softDelete.value
        #expect(vm.selectedItemId == "b")
        #expect(vm.errorMessage != nil)
    }

    @MainActor
    private func signedInViewModel(
        _ harness: TestStoreHarness,
        _ defaults: UserDefaults
    ) async throws -> VaultSplitViewModel {
        harness.engine.storedItems = [
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let vm = VaultSplitViewModel(userDefaults: defaults)
        vm.selectedSection = .allItems
        return vm
    }

    @Test
    @MainActor
    func mostUsedListKeepsItsOrderWhileUsesAreRecordedUntilTheListIsOpenedAgain() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await signedInViewModel(harness, defaults)

        vm.refreshUsageSnapshot(in: harness.store)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b"])

        harness.store.recordUsage(for: "b")
        harness.store.recordUsage(for: "b")
        _ = harness.store.copySensitive("x", forItemId: "b")
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b"])

        vm.selectedSection = .logins
        vm.selectedSection = .allItems
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "a"])
    }

    @Test
    @MainActor
    func mostUsedListTakesANewSnapshotOnFolderSortKeyAndOpenChanges() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await signedInViewModel(harness, defaults)

        vm.refreshUsageSnapshot(in: harness.store)
        harness.store.recordUsage(for: "b")
        vm.selectedFolderId = "folder-1"
        vm.selectedFolderId = nil
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "a"])

        harness.store.recordUsage(for: "a")
        harness.store.recordUsage(for: "a")
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "a"])
        vm.sortKeySelection = .name
        vm.sortKeySelection = .mostUsed
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["a", "b"])

        harness.store.recordUsage(for: "b")
        harness.store.recordUsage(for: "b")
        harness.store.recordUsage(for: "b")
        vm.refreshUsageSnapshot(in: harness.store)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "a"])
    }

    @Test
    @MainActor
    func refreshingTheUsageSnapshotInvalidatesReadersOfTheFilteredList() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await signedInViewModel(harness, defaults)

        vm.refreshUsageSnapshot(in: harness.store)
        harness.store.recordUsage(for: "b")
        harness.store.recordUsage(for: "b")

        let changed = ChangeFlag()
        let first = withObservationTracking {
            vm.filteredItems(in: harness.store).map(\.id)
        } onChange: {
            changed.fire()
        }
        #expect(first == ["a", "b"])
        #expect(!changed.isSet)

        vm.refreshUsageSnapshot(in: harness.store)
        #expect(changed.isSet)
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["b", "a"])
    }

    @Test
    @MainActor
    func itemAddedAfterTheSnapshotStillAppearsInMostUsed() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await signedInViewModel(harness, defaults)

        vm.refreshUsageSnapshot(in: harness.store)
        harness.store.recordUsage(for: "a")
        _ = try await harness.store.createItem(
            NewFfiVaultItem(
                organizationId: nil,
                folderId: nil,
                cipherType: .secureNote,
                name: "Zulu",
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: nil,
                secureNote: FfiVaultSecureNote(noteType: 0),
                card: nil,
                identity: nil
            )
        )
        let ids = vm.filteredItems(in: harness.store).map(\.id)
        #expect(ids.count == 3)
        #expect(ids.first == "a")
        #expect(ids.last != "a")
    }

    @MainActor
    private func categoryViewModel(
        _ harness: TestStoreHarness,
        _ defaults: UserDefaults
    ) async throws -> VaultSplitViewModel {
        harness.engine.storedFolders = [
            FfiVaultFolder(id: "folder-empty", name: "Empty", creationDate: nil, revisionDate: nil),
        ]
        harness.engine.storedItems = [
            TestFixtures.login(id: "l1", name: "Bank"),
            TestFixtures.card(id: "c1", name: "Visa"),
        ]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        return VaultSplitViewModel(userDefaults: defaults)
    }

    private static let emptyTypeSections: [VaultSidebarSection] = [
        .apiCredentials, .identities, .secureNotes, .environments, .sshKeys, .favorites,
    ]

    private static let alwaysVisibleSections: [VaultSidebarSection] = [
        .allItems, .watchtower, .folder(id: "folder-empty"), .trash,
    ]

    @Test
    @MainActor
    func hidingEmptyCategoriesKeepsPopulatedAndStructuralRows() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await categoryViewModel(harness, defaults)

        #expect(vm.hidesEmptyCategories)
        for section in [VaultSidebarSection.logins, .cards] + Self.alwaysVisibleSections {
            #expect(vm.isSidebarSectionVisible(section, in: harness.store), "\(section)")
        }
        for section in Self.emptyTypeSections {
            #expect(!vm.isSidebarSectionVisible(section, in: harness.store), "\(section)")
        }
    }

    @Test
    @MainActor
    func showingEmptyCategoriesRevealsEveryRow() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await categoryViewModel(harness, defaults)

        vm.hidesEmptyCategories = false
        for section in [VaultSidebarSection.logins, .cards] + Self.alwaysVisibleSections + Self.emptyTypeSections {
            #expect(vm.isSidebarSectionVisible(section, in: harness.store), "\(section)")
        }
    }

    @Test
    @MainActor
    func aSelectedEmptyCategoryStaysVisibleUntilTheSelectionMovesAway() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let vm = try await categoryViewModel(harness, defaults)

        vm.hidesEmptyCategories = false
        vm.selectedSection = .identities
        vm.hidesEmptyCategories = true
        #expect(vm.isSidebarSectionVisible(.identities, in: harness.store))
        #expect(!vm.isSidebarSectionVisible(.sshKeys, in: harness.store))

        vm.selectedSection = .logins
        #expect(!vm.isSidebarSectionVisible(.identities, in: harness.store))
    }

    @Test
    @MainActor
    func hidesEmptyCategoriesDefaultsOnAndPersistsInTheSuite() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = VaultSplitViewModel(userDefaults: defaults)
        #expect(first.hidesEmptyCategories)

        first.hidesEmptyCategories = false
        #expect(VaultSplitViewModel(userDefaults: defaults).hidesEmptyCategories == false)

        first.hidesEmptyCategories = true
        #expect(VaultSplitViewModel(userDefaults: defaults).hidesEmptyCategories)
    }
}
