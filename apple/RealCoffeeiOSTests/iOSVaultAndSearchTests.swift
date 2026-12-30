import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSVaultAndSearchTests {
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
