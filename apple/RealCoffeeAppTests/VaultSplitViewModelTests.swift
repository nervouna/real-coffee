import Foundation
import RealCoffeeKit
import Testing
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

    @MainActor
    private func trashFixture() async throws -> (TestStoreHarness, VaultSplitViewModel, TrashMoveGate) {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = [
            TestFixtures.login(id: "a", name: "Alpha"),
            TestFixtures.login(id: "b", name: "Bravo"),
            TestFixtures.login(id: "t", name: "Trashed", deletedDate: "2026-12-01T00:00:00Z"),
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
        .apiCredentials, .identities, .secureNotes, .sshKeys, .favorites,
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
