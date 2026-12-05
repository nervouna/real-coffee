import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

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

    @Test
    @MainActor
    func sidebarFilteringCoversCategoriesApiKeysFoldersAndTrash() async throws {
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
                id: "api-1",
                name: "OpenAI API",
                notes: "Production",
                fields: [
                    FfiVaultField(name: "API Key", fieldType: .hidden, value: "sk-proj-1234567890", linkedId: nil),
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
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-1", "api-1"])

        vm.selectedSection = .logins
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["login-1"])

        vm.selectedSection = .apiKeys
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["api-1"])

        vm.selectedSection = .cards
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["card-1"])

        vm.selectedSection = .identities
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["id-1"])

        vm.selectedSection = .secureNotes
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["api-1", "note-1"])

        vm.selectedSection = .folder(id: "folder-cloud")
        #expect(Set(vm.filteredItems(in: harness.store).map(\.id)) == ["login-1", "api-1"])

        vm.selectedSection = .trash
        #expect(vm.filteredItems(in: harness.store).map(\.id) == ["trash-1"])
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
    func folderCreationAndTrashRestoreDeleteFlow() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        harness.engine.storedItems = [
            TestFixtures.login(id: "login-1", name: "GitHub"),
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
        #expect(harness.store.items.isEmpty)
        #expect(harness.store.deletedItems.isEmpty)
    }
}
