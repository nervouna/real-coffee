import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSVaultAndSearchTests {
    @Test
    @MainActor
    func environmentChipAndRowsUseSavedNotesAcrossCategoriesFoldersAndSearch() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let old = iOSTestFixtures.secureNote(
            id: "old", name: "Alpha", notes: "# marker\nREGION=west\nREGION=east", folderId: "work", favorite: true
        )
        var gated = iOSTestFixtures.secureNote(
            id: "gated", name: "Project", notes: "# comment\nPRIVATE_NAME=privatevalue", folderId: "work"
        )
        gated.reprompt = 1
        var trash = iOSTestFixtures.secureNote(id: "trash", name: "Removed", notes: "REGION=old")
        trash.deletedDate = "2026-12-20T00:00:00Z"
        let ordinary = iOSTestFixtures.secureNote(id: "plain", name: ".env", notes: "A checklist")
        let invalid = iOSTestFixtures.secureNote(id: "invalid", name: ".env", notes: "REGION=hidden\nplain text")
        let comment = iOSTestFixtures.secureNote(id: "comment", name: ".env", notes: "# REGION=ignored")
        var other = [
            iOSTestFixtures.login(id: "login", name: "Account"),
            iOSTestFixtures.login(id: "api", name: "Service", isApiCredential: true),
            iOSTestFixtures.card(id: "card", name: "Card"),
            iOSTestFixtures.identity(id: "identity", name: "Contact"),
            iOSTestFixtures.sshKey(id: "ssh", name: "Key"),
        ]
        for index in other.indices { other[index].notes = "REGION=other" }
        harness.engine.storedItems = [old, gated, trash, ordinary, invalid, comment] + other
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid", masterPassword: UUID().uuidString
        )
        let chips = iOSVaultCategories.chips
        let notes = try #require(chips.firstIndex { $0.section == .secureNotes })
        let chip = try #require(chips.dropFirst(notes + 1).first)
        #expect(chip.section == .environments)
        #expect(chip.title == "Environments")
        #expect(chip.systemImage == "chevron.left.forwardslash.chevron.right")
        #expect(model.count(for: .environments, in: store) == 2)
        let synced = iOSTestFixtures.secureNote(
            id: "synced", name: "Zulu", notes: "REGION=", folderId: "home"
        )
        harness.engine.storedItems.append(synced)
        try await store.sync()
        let before = harness.engine.localChangeCount()
        let matches = [old.id, gated.id, synced.id]
        let noteIDs = matches + [ordinary.id, invalid.id, comment.id]
        let categories: [(VaultSidebarSection, [String])] = [
            (.allItems, noteIDs + other.map(\.id)), (.secureNotes, noteIDs), (.favorites, [old.id]),
            (.folder(id: "work"), [old.id, gated.id]), (.trash, [trash.id]), (.environments, matches),
        ]
        for (section, ids) in categories {
            model.selectedSection = section
            #expect(model.filteredItems(in: store).map(\.id).sorted() == ids.sorted())
            #expect(model.count(for: section, in: store) == ids.count)
        }
        for item in [old, gated, synced] {
            let row = iOSVaultRowAppearance(item: item, store: store)
            #expect(row.systemImage == chip.systemImage)
            #expect(!row.offersCopy)
            let suppressed = iOSVaultRowAppearance.quickSecret(for: item) == nil
            #expect(suppressed)
        }
        #expect(iOSVaultRowAppearance(item: old, store: store).subtitle == "2 variables")
        #expect(iOSVaultRowAppearance(item: synced, store: store).subtitle == "1 variable")
        #expect(iOSVaultRowAppearance(item: gated, store: store).subtitle == nil)
        #expect(iOSVaultRowAppearance(item: invalid, store: store).subtitle == nil)
        #expect(!iOSVaultRowAppearance(item: invalid, store: store).offersCopy)
        #expect(iOSVaultRowAppearance(item: ordinary, store: store).offersCopy)
        for item in [invalid, ordinary, comment, trash] + other {
            #expect(iOSVaultRowAppearance(item: item, store: store).systemImage != chip.systemImage)
        }
        model.itemListSort = VaultItemSort(key: .name, ascending: false)
        #expect(model.filteredItems(in: store).map(\.id) == [synced.id, gated.id, old.id])
        model.selectedFolderId = "work"
        #expect(model.filteredItems(in: store).map(\.id) == [gated.id, old.id])
        let prior = iOSVaultNavigation(store: store, model: model, displayed: model.filteredItems(in: store))
        let target = try #require(store.itemVersion(for: gated.id))
        model.searchQuery = "region"
        #expect(model.filteredItems(in: store).map(\.id) == [old.id])
        #expect(model.count(for: .environments, in: store) == 2)
        prior.selection.wrappedValue = gated.id
        prior.compactPath.wrappedValue = [gated.id]
        #expect(model.openVaultItemId == nil)
        let hiddenTarget = prior.currentItem(for: target) == nil
        #expect(hiddenTarget)
        for query in ["west", "marker", "private_name", "privatevalue", "comment"] {
            model.searchQuery = query
            let hidden = model.filteredItems(in: store).isEmpty
            #expect(hidden)
        }
        model.searchQuery = "Project"
        #expect(model.filteredItems(in: store).map(\.id) == [gated.id])
        model.selectedFolderId = "empty"
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.isSidebarSectionVisible(.environments, in: store))
        let empty = iOSVaultInput(store: store, model: model, compact: false, search: iOSVariableSearch())
        #expect(empty.isAvailable)
        model.selectVaultSection(.allItems, store: store)
        #expect(!model.isSidebarSectionVisible(.environments, in: store))
        model.selectVaultSection(.environments, store: store)
        #expect(model.selectedSection == .allItems)
        model.hidesEmptyCategories = false
        #expect(model.isSidebarSectionVisible(.environments, in: store))
        model.selectVaultSection(.environments, store: store)
        #expect(!empty.isAvailable)
        model.selectSavedVaultItem(old, compact: false, store: store)
        #expect(model.visibleVaultItemId == nil)
        model.selectVaultFolder(nil, store: store)
        model.selectSavedVaultItem(ordinary, compact: false, store: store)
        #expect(model.visibleVaultItemId == nil)
        #expect(harness.engine.localChangeCount() == before)
    }

    @Test
    @MainActor
    func onlyOrdinaryNotesOfferWholeNoteSwipeAcrossListsAndSearch() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let configuration = iOSTestFixtures.secureNote(
            id: "config", name: "Project", notes: "# heading\nexport REGION=north\nREGION=south", favorite: true
        )
        let ordinary = iOSTestFixtures.secureNote(
            id: "ordinary", name: "Checklist", notes: "Read the handbook", favorite: true
        )
        let malformed = iOSTestFixtures.secureNote(
            id: "incomplete", name: "Draft", notes: "REGION='missing", favorite: true
        )
        var gated = configuration
        gated.id = "protected"
        gated.reprompt = 1
        harness.engine.storedItems = [configuration, ordinary, malformed, gated]
        _ = try await store.signIn(
            baseUrl: "https://vault.example", email: "test@example.invalid", masterPassword: UUID().uuidString
        )
        let model = VaultSplitViewModel()
        for section in [VaultSidebarSection.allItems, .secureNotes, .favorites] {
            model.selectedSection = section
            model.searchQuery = ""
            let items = model.filteredItems(in: store)
            #expect(items.count == 4)
            let swipeIDs = items.filter { iOSVaultRowAppearance.quickSecret(for: $0) != nil }.map(\.id)
            #expect(swipeIDs == [ordinary.id])
            model.searchQuery = "region"
            let matches = model.filteredItems(in: store)
            #expect(matches.map(\.id) == [configuration.id])
            let noSwipe = matches.allSatisfy { iOSVaultRowAppearance.quickSecret(for: $0) == nil }
            #expect(noSwipe)
            for query in ["north", "heading", "missing"] {
                model.searchQuery = query
                let absent = model.filteredItems(in: store).isEmpty
                #expect(absent)
            }
        }
        #expect(iOSVaultRowAppearance.subtitle(of: configuration) == "2 variables")
        #expect(iOSVaultRowAppearance.subtitle(of: gated) == nil)
        #expect(iOSVaultRowAppearance.subtitle(of: malformed) == nil)
        let copy = try #require(iOSVaultRowAppearance.quickSecret(for: ordinary))
        #expect(copy.label == "Notes")
        let exact = copy.value == ordinary.notes
        #expect(exact)
        for item in [ordinary, malformed] {
            model.openItemDetail(id: item.id)
            let access = try #require(iOSDetailAccess(
                store: store, splitViewModel: model, item: item, showsVaultItem: false
            ))
            guard case .plain(let text) = access.notesContent() else {
                Issue.record("Expected a plain Notes section")
                continue
            }
            let original = text == item.notes
            #expect(original)
        }
    }

    @Test
    @MainActor
    func categoryFolderAndSearchFrecencyFilteringWorkTogether() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let workFolder = FfiVaultFolder(
            id: "folder-work",
            name: "Work",
            creationDate: nil,
            revisionDate: nil
        )
        let personalFolder = FfiVaultFolder(
            id: "folder-personal",
            name: "Personal",
            creationDate: nil,
            revisionDate: nil
        )
        harness.engine.storedFolders = [workFolder, personalFolder]
        harness.engine.storedItems = [
            iOSTestFixtures.login(
                id: "login-work",
                name: "Portal Alpha",
                username: "alice@work.example",
                password: "Strong!Password#1",
                uri: "https://alpha.work.example",
                folderId: workFolder.id,
                favorite: true
            ),
            iOSTestFixtures.login(
                id: "login-personal",
                name: "Portal Beta",
                username: "alice@home.example",
                password: "Strong!Password#2",
                uri: "https://beta.home.example",
                folderId: personalFolder.id,
                favorite: false
            ),
            iOSTestFixtures.secureNote(
                id: "secret-1",
                name: "OpenAI",
                notes: nil,
                fields: [FfiVaultField(name: "token", fieldType: .hidden, value: "sk-1234567890", linkedId: nil)],
                folderId: workFolder.id,
                favorite: true
            ),
            iOSTestFixtures.secureNote(
                id: "note-1",
                name: "Recovery Codes",
                notes: "Stored offline",
                folderId: personalFolder.id
            ),
            iOSTestFixtures.card(id: "card-1", name: "Corporate Visa", folderId: workFolder.id),
            iOSTestFixtures.identity(id: "id-1", name: "Alice Identity"),
            iOSTestFixtures.login(id: "trash-1", name: "Old Account", deletedDate: "2026-12-01T00:00:00Z"),
        ]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        vm.selectedSection = .allItems
        #expect(vm.filteredItems(in: harness.store).count == 6)

        vm.selectedSection = .logins
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-work", "login-personal"])

        vm.selectedFolderId = workFolder.id
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["login-work"])

        vm.selectedSection = .allItems
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-work", "secret-1", "card-1"])

        vm.selectedFolderId = nil
        vm.selectedSection = .secureNotes
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["secret-1", "note-1"])

        vm.selectedSection = .cards
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["card-1"])

        vm.selectedSection = .identities
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["id-1"])

        vm.selectedSection = .trash
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["trash-1"])

        vm.selectedSection = .allItems
        for _ in 0..<10 {
            harness.store.recordUsage(for: "login-personal")
        }
        vm.searchQuery = "Portal"
        let searchIds = vm.filteredItems(in: harness.store).map(\.id)
        #expect(searchIds.first == "login-personal")
    }

    @Test
    @MainActor
    func clipboardBannerTracksCopyAutoClearCountdownAndTotp() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.store.clipboardClearTimeoutSeconds = 30

        let login = iOSTestFixtures.login(
            id: "totp-item",
            name: "GitHub",
            username: "octocat",
            password: "MySecretPassword!1",
            totp: "JBSWY3DPEHPK3PXP"
        )
        harness.engine.storedItems = [login]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let banner = ClipboardBannerController()
        let copyTime = Date(timeIntervalSince1970: 1_765_000_000)
        banner.copySensitive(
            "MySecretPassword!1",
            label: "Password",
            forItemId: login.id,
            store: harness.store,
            now: copyTime
        )

        #expect(banner.isVisible)
        #expect(banner.copiedLabel == "Password")
        #expect(banner.remainingSeconds(at: copyTime.addingTimeInterval(10)) == 20)
        #expect(harness.pasteboard.string == "MySecretPassword!1")

        try banner.copyTotp(for: login, timestampSecs: 59, store: harness.store, now: copyTime)
        #expect(banner.copiedLabel == "TOTP Code")
        #expect(harness.pasteboard.string?.count == 6)

        banner.clearClipboardNow(store: harness.store)
        #expect(!banner.isVisible)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    @MainActor
    func trashNeedsConfirmationAndCancelKeepsTheItem() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [iOSTestFixtures.login(id: "login-1", name: "GitHub")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let vm = VaultSplitViewModel()
        let item = try #require(harness.store.items.first)

        vm.requestTrash(item, from: .list, store: harness.store)
        #expect(vm.pendingTrash == PendingTrash(id: "login-1", name: "GitHub", origin: .list))
        #expect(harness.store.items.map(\.id) == ["login-1"])

        vm.cancelTrash()
        if let pending = vm.takePendingTrash() {
            await vm.softDelete(id: pending.id, store: harness.store)
        }
        #expect(harness.store.items.map(\.id) == ["login-1"])

        vm.selectedItemId = item.id
        vm.requestTrash(item, from: .detail, store: harness.store)
        if let pending = vm.takePendingTrash() {
            await vm.softDelete(id: pending.id, store: harness.store)
        }
        #expect(vm.pendingTrash == nil)
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.map(\.id) == ["login-1"])
    }

    @Test
    @MainActor
    func crudTrashRestoreDeleteAndSyncFlow() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [iOSTestFixtures.login(id: "login-1", name: "GitHub")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let vm = VaultSplitViewModel()
        await vm.sync(store: harness.store)
        #expect(harness.engine.syncCallCount == 1)

        vm.newFolderName = "Cloud"
        await vm.createFolder(store: harness.store)
        #expect(harness.store.folders.map(\.name) == ["Cloud"])

        await vm.softDelete(id: "login-1", store: harness.store)
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.map(\.id) == ["login-1"])

        await vm.restore(id: "login-1", store: harness.store)
        #expect(harness.store.items.map(\.id) == ["login-1"])

        await vm.deletePermanently(id: "login-1", store: harness.store)
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.isEmpty)
    }
}
