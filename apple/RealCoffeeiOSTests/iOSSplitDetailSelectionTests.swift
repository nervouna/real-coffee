import Foundation
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSSplitDetailSelectionTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private func environmentList(_ model: VaultSplitViewModel, _ store: VaultStore) -> iOSVaultNavigation {
        iOSVaultNavigation(store: store, model: model, displayed: model.filteredItems(in: store))
    }

    @MainActor
    private func open(
        _ id: String, compact: Bool, model: VaultSplitViewModel, store: VaultStore
    ) throws -> iOSDetailAccess {
        let list = environmentList(model, store)
        if compact {
            list.compactPath.wrappedValue = [id]
        } else {
            list.selection.wrappedValue = id
        }
        model.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
        #expect(list.selection.wrappedValue == id)
        #expect(list.compactPath.wrappedValue == [id])
        #expect(model.selectedItemId == id)
        return try #require(iOSDetailAccess(store: store, splitViewModel: model, itemId: id, showsVaultItem: true))
    }

    @MainActor
    private func environmentActions(_ detail: iOSDetailAccess) throws -> iOSEnvironmentActions {
        guard case .environment(let note) = detail.notesContent() else { throw POSIXError(.EINVAL) }
        return iOSEnvironmentActions(note: note, access: detail, clipboardBanner: ClipboardBannerController())
    }

    @Test(arguments: [VaultSidebarSection.allItems, .secureNotes, .environments, .watchtower])
    @MainActor
    func detailFollowsRevisionsButNotAnUnlockedAccountReplacement(_ section: VaultSidebarSection) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let id = "same"
        let vault = section != .watchtower
        var item = vault
            ? iOSTestFixtures.secureNote(id: id, name: "Project", notes: "HOST=old")
            : iOSTestFixtures.login(id: id, name: "Login")
        harness.engine.storedItems = [item]
        try store.reloadItemsFromSharedStorage()
        if vault { model.selectVaultSection(section, store: store) }
        let list = environmentList(model, store)
        let first = try #require(store.itemVersion(for: id))
        item.favorite.toggle()
        try await store.updateItem(item)
        list.selection.wrappedValue = id
        list.compactPath.wrappedValue = [id]
        #expect(model.openVaultItemId == nil)
        let stale = list.currentItem(for: first) == nil
        #expect(stale)
        let detail: iOSDetailAccess
        if vault {
            detail = try open(id, compact: false, model: model, store: store)
        } else {
            model.openItemDetail(id: id)
            detail = try #require(iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: false))
        }
        let opening = detail.scope.target.version
        let session = store.sessionEpoch
        harness.engine.storedItems[0].name = "Updated"
        try await store.sync()
        #expect(iOSDetailAccess.itemForDisplay(id, openedAt: opening, store: store)?.name == "Updated")
        #expect(!detail.isCurrent)
        let old = environmentList(model, store)
        harness.engine.storedItems[0].name = "Other account"
        _ = try await store.signIn(
            baseUrl: "https://vault.example", email: "other@example.invalid", masterPassword: UUID().uuidString
        )
        #expect(store.status == .unlocked)
        #expect(store.sessionEpoch != session)
        #expect(store.publishedItem(for: id)?.name == "Other account")
        let closed = iOSDetailAccess.itemForDisplay(id, openedAt: opening, store: store) == nil
        #expect(closed)
        let current = try #require(store.itemVersion(for: id))
        #expect(iOSDetailAccess.itemForDisplay(id, openedAt: current, store: store)?.name == "Other account")
        model.closeVaultItem(store: store)
        old.selection.wrappedValue = id
        old.compactPath.wrappedValue = [id]
        #expect(model.openVaultItemId == nil)
    }

    @Test(arguments: [true, false])
    @MainActor
    func savedEditsAndSyncCannotReopenALapsedEnvironment(compact: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let id = "workspace"
        let original = iOSTestFixtures.secureNote(id: id, name: "Project", notes: "Ordinary text")
        harness.engine.storedItems = [original]
        try await store.sync()
        model.selectVaultSection(.secureNotes, store: store)
        let plain = try open(id, compact: compact, model: model, store: store)
        let draft = ItemEditorMode.edit(original, access: plain.scope).draft
        draft.notes = "PORT=123"
        #expect(model.count(for: .environments, in: store) == 0)
        let saved = await draft.saveIfCurrent(access: plain.scope, store: store)
        try #require(saved?.id == id)
        #expect(model.count(for: .environments, in: store) == 1)
        model.selectVaultSection(.environments, store: store)
        #expect(model.compactVaultPath.isEmpty)
        let detail = try open(id, compact: compact, model: model, store: store)
        let stale = environmentList(model, store)
        let actions = try environmentActions(detail)
        let row = try #require(actions.rows().first)
        let menu = actions.handlers(for: row)
        menu.toggleReveal?()
        #expect(actions.rows().first?.value != nil)
        let search = iOSVariableSearch()
        var focused = false
        search.install(actions) { focused = true }
        let input = iOSVaultInput(store: store, model: model, compact: compact, search: search)
        let flow = iOSEnvironmentExport()
        let request = try #require(flow.stage(actions))
        flow.confirm(request)
        let document = try #require(flow.document)
        harness.engine.storedItems[0].notes = "PORT='broken"
        try await store.sync()
        #expect(model.filteredItems(in: store).isEmpty)
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.isSidebarSectionVisible(.environments, in: store))
        #expect(stale.selection.wrappedValue == nil)
        #expect(stale.compactPath.wrappedValue.isEmpty)
        harness.engine.storedItems[0].notes = "PORT=456"
        try await store.sync()
        #expect(model.filteredItems(in: store).map(\.id) == [id])
        model.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
        stale.compactPath.wrappedValue = [id]
        stale.selection.wrappedValue = id
        #expect(model.openVaultItemId == nil)
        #expect(model.selectedItem(in: store) == nil)
        #expect(!detail.isCurrent)
        #expect(actions.rows().isEmpty)
        menu.toggleReveal?()
        menu.copy()
        #expect(harness.pasteboard.string == nil)
        input.find(owner: .vault) { focused = true }
        #expect(!focused)
        let transferred = (try? document.contents()) != nil
        #expect(!transferred)
        let valid = try open(id, compact: compact, model: model, store: store)
        let editor = try #require(iOSEnvironmentSource(detail: valid, editing: true))
        defer { editor.close() }
        editor.mode?.draft.notes = "Ordinary again"
        #expect(model.count(for: .environments, in: store) == 1)
        let save = try #require(editor.submit(onSaved: nil, dismiss: {}))
        await save.value
        #expect(model.compactVaultPath.isEmpty)
        #expect(model.selectedItemId == nil)
        #expect(model.count(for: .environments, in: store) == 0)
        #expect(model.count(for: .secureNotes, in: store) == 1)
        model.selectVaultSection(.secureNotes, store: store)
        model.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
        #expect(model.openVaultItemId == nil)
        #expect(model.selectedItemId == nil)
    }

    @Test(arguments: [true, false])
    @MainActor
    func protectedEnvironmentRetainsOnlyVerifiedMetadataApprovalUntilLeavingItsSelection(compact: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let watchtower = VaultSplitViewModel(userDefaults: harness.userDefaults)
        var item = iOSTestFixtures.secureNote(id: "protected", name: "Project", notes: "REGION=north", folderId: "work")
        item.reprompt = 1
        harness.engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        model.selectVaultSection(.environments, store: store)
        let initial = try open(item.id, compact: compact, model: model, store: store)
        #expect(!initial.canReadFields)
        #expect(initial.notesContent() == nil)
        #expect(iOSEnvironmentSource(detail: initial, editing: false) == nil)
        #expect(iOSEnvironmentSource(detail: initial, editing: true) == nil)
        let search = iOSVariableSearch()
        let input = iOSVaultInput(store: store, model: model, compact: compact, search: search)
        #expect(input.route(.find, owner: .vault) == (compact ? nil : .searchVault))
        model.repromptPassword = Self.masterPassword
        try #require(await model.submitRepromptPassword(for: item, store: store))
        var actions = try environmentActions(initial)
        model.searchQuery = "REGION"
        let hidden = model.filteredItems(in: store).isEmpty
        #expect(hidden)
        model.searchQuery = "Project"
        #expect(model.filteredItems(in: store).map(\.id) == [item.id])
        model.searchQuery = ""
        var focused = 0
        for metadata in ["favorite", "folder"] {
            let current = iOSVaultInput(store: store, model: model, compact: compact, search: search)
            search.install(actions) { focused += 1 }
            current.find(owner: .vault) { Issue.record("Expected Find Variable") }
            let menu = actions.handlers(for: try #require(actions.rows().first))
            menu.toggleReveal?()
            #expect(actions.rows().first?.value != nil)
            let source = try #require(iOSEnvironmentSource(detail: actions.access, editing: false))
            defer { source.close() }
            if metadata == "favorite" {
                item.favorite.toggle()
            } else {
                item.folderId = "home"
            }
            try await store.updateItem(item)
            #expect(model.selectedItemId == item.id)
            #expect(model.compactVaultPath == [item.id])
            #expect(source.text == nil)
            #expect(actions.rows().isEmpty)
            #expect(!actions.canExport)
            menu.copy()
            current.find(owner: .vault) { Issue.record("Stale command reached vault search") }
            let replacement = try #require(iOSDetailAccess(
                store: store, splitViewModel: model, item: item, showsVaultItem: true
            ))
            actions = try environmentActions(replacement)
            #expect(actions.rows().allSatisfy { $0.value == nil })
            #expect(iOSVaultRowAppearance(item: item, store: store).subtitle == nil)
            #expect(!iOSVaultRowAppearance(item: item, store: store).offersCopy)
        }
        #expect(focused == 2)
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
        let oldMenu = actions.handlers(for: try #require(actions.rows().first))
        iOSTab.vault.leave(vault: model, watchtower: watchtower)
        watchtower.openItemDetail(id: "bank")
        let bank = try Self.bank(in: store)
        await Self.revealWithMasterPassword(bank, viewModel: watchtower, store: store)
        iOSTab.watchtower.leave(vault: model, watchtower: watchtower)
        #expect(!watchtower.isRevealed(bank, store: store))
        #expect(model.selectedSection == .environments)
        #expect(model.compactVaultPath == [item.id])
        let returned = try open(item.id, compact: !compact, model: model, store: store)
        #expect(!returned.canReadFields)
        #expect(!actions.isAvailable)
        model.repromptPassword = Self.masterPassword
        try #require(await model.submitRepromptPassword(for: item, store: store))
        oldMenu.copy()
        #expect(harness.pasteboard.string == nil)
        item.notes = "REGION=south"
        try await store.updateItem(item)
        #expect(model.selectedItemId == item.id)
        #expect(!model.isRevealed(item, store: store))
        model.selectVaultFolder("home", store: store)
        let scoped = try open(item.id, compact: compact, model: model, store: store)
        model.repromptPassword = Self.masterPassword
        try #require(await model.submitRepromptPassword(for: item, store: store))
        let authorized = try environmentActions(scoped)
        let previous = environmentList(model, store)
        item.folderId = "work"
        try await store.updateItem(item)
        item.folderId = "home"
        try await store.updateItem(item)
        previous.selection.wrappedValue = item.id
        model.keepVaultItemDetailSelected(id: item.id, isVisible: true, store: store)
        #expect(model.compactVaultPath.isEmpty)
        #expect(model.selectedItemId == nil)
        #expect(authorized.rows().isEmpty)
        let fresh = try open(item.id, compact: compact, model: model, store: store)
        #expect(!fresh.canReadFields)
    }

    enum EnvironmentInterruption: Sendable, CaseIterable {
        case edit, trash, restore, lock, unlock, signOut, replaceAccount, switchRow
    }

    @Test(.serialized, arguments: [true, false], EnvironmentInterruption.allCases)
    @MainActor
    func lateSyncCannotRestoreAnOldEnvironmentOrItsActions(
        compact: Bool, interruption: EnvironmentInterruption
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let item = iOSTestFixtures.secureNote(id: "old", name: "Original", notes: "FIRST=one")
        let other = iOSTestFixtures.secureNote(id: "other", name: "Second", notes: "NEXT=two")
        harness.engine.storedItems = [item, other]
        try store.reloadItemsFromSharedStorage()
        model.selectVaultSection(.environments, store: store)
        let detail = try open(item.id, compact: compact, model: model, store: store)
        let previous = environmentList(model, store)
        let actions = try environmentActions(detail)
        let menu = actions.handlers(for: try #require(actions.rows().first))
        menu.toggleReveal?()
        let source = try #require(iOSEnvironmentSource(detail: detail, editing: false))
        defer { source.close() }
        let (signal, entered) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        harness.engine.holdNextSnapshot {
            entered.yield(true)
            guard release.wait(timeout: .now() + 30) == .success else { throw POSIXError(.ETIMEDOUT) }
        }
        let sync = Task { @MainActor in
            defer { entered.finish() }
            try await store.sync()
        }
        var iterator = signal.makeAsyncIterator()
        let held = await iterator.next()
        try #require(held == true)
        var expected = [item.id, other.id]
        var selected: String?
        switch interruption {
        case .edit:
            var updated = item
            updated.notes = "Plain text"
            try await store.updateItem(updated)
            expected = [other.id]
        case .trash, .restore:
            await model.softDelete(id: item.id, store: store)
            #expect(model.count(for: .environments, in: store) == 1)
            #expect(model.count(for: .trash, in: store) == 1)
            #expect(model.compactVaultPath.isEmpty)
            if interruption == .restore {
                await model.restore(id: item.id, store: store)
            } else {
                expected = [other.id]
            }
        case .lock, .unlock:
            try await store.lock()
            #expect(model.count(for: .environments, in: store) == 0)
            #expect(model.compactVaultPath.isEmpty)
            if interruption == .unlock {
                try await store.unlockWithPassword(Self.masterPassword)
            } else {
                expected = []
            }
        case .signOut:
            try await store.signOut()
            expected = []
        case .replaceAccount:
            harness.engine.storedItems = [
                iOSTestFixtures.secureNote(id: item.id, name: "Other account", notes: "NEW=1\nNEW=2")
            ]
            _ = try await store.signIn(
                baseUrl: "https://vault.example", email: "other@example.invalid", masterPassword: UUID().uuidString
            )
            expected = [item.id]
        case .switchRow:
            _ = try open(other.id, compact: compact, model: model, store: store)
            selected = other.id
        }
        release.signal()
        try await sync.value
        previous.selection.wrappedValue = item.id
        previous.compactPath.wrappedValue = [item.id]
        model.keepVaultItemDetailSelected(id: item.id, isVisible: true, store: store)
        previous.compactPath.wrappedValue = []
        #expect(model.selectedItemId == selected)
        #expect(model.openVaultItemId == selected)
        #expect(model.compactVaultPath == (selected.map { [$0] } ?? []))
        #expect(model.count(for: .environments, in: store) == expected.count)
        #expect(model.filteredItems(in: store).map(\.id).sorted() == expected.sorted())
        #expect(!detail.isCurrent)
        #expect(actions.rows().isEmpty)
        #expect(!actions.canExport)
        #expect(source.text == nil)
        menu.copy()
        #expect(harness.pasteboard.string == nil)
        if interruption == .replaceAccount {
            #expect(store.publishedNoteSubtitle(for: item.id) == "2 variables")
        }
        if expected.contains(item.id), selected == nil {
            let current = try open(item.id, compact: compact, model: model, store: store)
            let currentActions = try environmentActions(current)
            #expect(currentActions.rows().allSatisfy { $0.value == nil })
            #expect(actions.rows().isEmpty)
        }
    }

    @MainActor
    private static func signedInHarness() async throws -> iOSTestStoreHarness {
        var bank = iOSTestFixtures.login(
            id: "bank",
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123"
        )
        bank.reprompt = 1
        let harness = iOSTestStoreHarness.make()
        harness.engine.storedItems = [bank, iOSTestFixtures.login(id: "github", name: "GitHub")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        return harness
    }

    @MainActor
    private static func bank(in store: VaultStore) throws -> FfiVaultItem {
        try #require(store.items.first(where: { $0.id == "bank" }))
    }

    @MainActor
    private static func selectRow(
        _ id: String,
        replacing shown: String?,
        newDetailAppearsFirst: Bool,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) {
        viewModel.openVaultItemId = id
        if let shown {
            viewModel.keepVaultItemDetailSelected(id: shown, isVisible: true, store: store)
        }
        if newDetailAppearsFirst {
            viewModel.openItemDetail(id: id)
            if let shown {
                viewModel.hideItemDetail(id: shown, store: store)
            }
        } else {
            if let shown {
                viewModel.hideItemDetail(id: shown, store: store)
            }
            viewModel.openItemDetail(id: id)
        }
        viewModel.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
    }

    @MainActor
    private static func moveDetail(
        _ id: String,
        newDetailAppearsFirst: Bool,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) {
        if newDetailAppearsFirst {
            viewModel.openItemDetail(id: id)
            viewModel.hideItemDetail(id: id, store: store)
        } else {
            viewModel.hideItemDetail(id: id, store: store)
            viewModel.openItemDetail(id: id)
        }
        viewModel.keepVaultItemDetailSelected(id: id, isVisible: true, store: store)
    }

    @MainActor
    private static func revealWithMasterPassword(
        _ item: FfiVaultItem,
        viewModel: VaultSplitViewModel,
        store: VaultStore
    ) async {
        viewModel.repromptPassword = masterPassword
        #expect(await viewModel.submitRepromptPassword(for: item, store: store))
        #expect(viewModel.revealedItem(item, store: store)?.login?.password == "bank-password-123")
    }

    @Test(arguments: [true, false])
    @MainActor
    func selectingAnotherRowInTheListReplacesTheDetailAndHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)

        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        Self.selectRow("github", replacing: "bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "github")
        #expect(!viewModel.isRevealed(bank, store: store))

        Self.selectRow("bank", replacing: "github", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        #expect(harness.pasteboard.string == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func lockingEmptiesTheDetailColumnAndItStaysEmptyAfterUnlock(detailHiddenBeforeLock: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
        if detailHiddenBeforeLock {
            viewModel.hideItemDetail(id: "bank", store: store)
            #expect(viewModel.selectedItemId == "bank")
        }

        try await store.lock()
        viewModel.closeLockedVault()
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.compactVaultPath.isEmpty)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        if !detailHiddenBeforeLock {
            viewModel.hideItemDetail(id: "bank", store: store)
        }
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.presentedEditorMode == nil)

        try await store.unlockWithPassword(Self.masterPassword)
        #expect(viewModel.selectedItemId == nil)
        #expect(viewModel.openVaultItemId == nil)
        let bankAfterUnlock = try Self.bank(in: store)
        #expect(!viewModel.isRevealed(bankAfterUnlock, store: store))

        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        #expect(viewModel.revealedItem(bankAfterUnlock, store: store) == nil)
        await Self.revealWithMasterPassword(bankAfterUnlock, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func switchingTabsKeepsTheSelectedItemButHidesTheRepromptItemAgain() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(!viewModel.isRevealed(bank, store: store))
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        #expect(harness.pasteboard.string == nil)

        viewModel.openItemDetail(id: "bank")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItem(in: store)?.id == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func hidingTheDetailUnderLargeTypeKeepsItVerifiedUntilLargeTypeCloses() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
        let password = try #require(viewModel.largeTypeField(id: "password", of: bank))

        viewModel.showInLargeType(password, of: bank, store: store)
        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.isRevealed(bank, store: store))

        viewModel.dismissLargeType()
        viewModel.hideItemDetail(id: "bank", store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(!viewModel.isRevealed(bank, store: store))
    }

    @Test(arguments: [true, false])
    @MainActor
    func goingFromRegularToCompactKeepsTheOpenItemPushedButHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        #expect(viewModel.compactVaultPath == ["bank"])
        Self.moveDetail("bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)

        #expect(viewModel.compactVaultPath == ["bank"])
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        #expect(!viewModel.copySecret("bank-password-123", of: bank, store: store))
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func goingFromCompactToRegularKeepsTheOpenItemInTheDetailColumnButHidesTheRepromptItemAgain(
        newDetailAppearsFirst: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        Self.moveDetail("bank", newDetailAppearsFirst: newDetailAppearsFirst, viewModel: viewModel, store: store)

        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func theCompactBackButtonClosesTheItemAndHidesTheRepromptItemAgain(
        detailReactsBeforeDisappearing: Bool
    ) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.setCompactVaultPath([], store: store)
        if detailReactsBeforeDisappearing {
            viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
            viewModel.hideItemDetail(id: "bank", store: store)
        } else {
            viewModel.hideItemDetail(id: "bank", store: store)
            viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        }

        #expect(viewModel.compactVaultPath.isEmpty)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.selectedItemId == nil)
        #expect(!viewModel.isRevealed(bank, store: store))
    }

    @Test(arguments: [true, false])
    @MainActor
    func openingAnotherItemInWatchtowerDoesNotTakeTheVaultItemAway(compact: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        if compact {
            viewModel.setCompactVaultPath(["bank"], store: store)
            viewModel.openItemDetail(id: "bank")
        } else {
            Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)
        }
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)

        viewModel.hideItemDetail(id: "bank", store: store)
        viewModel.openItemDetail(id: "github")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        viewModel.leaveItemDetail(id: "github", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: false, store: store)
        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.compactVaultPath == ["bank"])

        viewModel.openItemDetail(id: "bank")
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test
    @MainActor
    func movingTheOpenItemToTrashKeepsItOpenAndDeletingItForGoodClosesIt() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.setCompactVaultPath(["bank"], store: store)
        viewModel.openItemDetail(id: "bank")

        await viewModel.softDelete(id: "bank", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        #expect(viewModel.compactVaultPath == ["bank"])
        #expect(viewModel.selectedItemId == "bank")

        await viewModel.deletePermanently(id: "bank", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)
        viewModel.closeVaultItem(store: store)
        #expect(viewModel.compactVaultPath.isEmpty)
        #expect(viewModel.openVaultItemId == nil)
        #expect(viewModel.selectedItemId == nil)
    }

    @Test
    @MainActor
    func restoringAnotherItemFromTheTrashListLetsTheRightPasswordUnlockTheShownItem() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        let bank = try Self.bank(in: store)
        await viewModel.softDelete(id: "github", store: store)
        Self.selectRow("bank", replacing: nil, newDetailAppearsFirst: true, viewModel: viewModel, store: store)

        await viewModel.restore(id: "github", store: store)
        viewModel.keepVaultItemDetailSelected(id: "bank", isVisible: true, store: store)

        #expect(viewModel.openVaultItemId == "bank")
        #expect(viewModel.selectedItemId == "bank")
        #expect(viewModel.revealedItem(bank, store: store) == nil)
        await Self.revealWithMasterPassword(bank, viewModel: viewModel, store: store)
    }

    @Test(arguments: [true, false])
    @MainActor
    func variableFindAndRevealsStayInTheAuthorizedColumn(newDetailAppearsFirst: Bool) async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        var item = iOSTestFixtures.secureNote(id: "config", name: "Config", notes: "HOST=old\nPORT=443")
        item.reprompt = 1
        harness.engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        model.setCompactVaultPath([item.id], store: store)
        model.openItemDetail(id: item.id)
        model.searchQuery = "Config"
        let search = iOSVariableSearch()
        var focusCount = 0
        var vaultCount = 0
        for compact in [true, false, true] {
            let input = iOSVaultInput(store: store, model: model, compact: compact, search: search)
            #expect(input.route(.find, owner: .vault) == (compact ? nil : .searchVault))
            let access = try #require(iOSDetailAccess(
                store: store, splitViewModel: model, item: item, showsVaultItem: true
            ))
            #expect(access.notesContent() == nil)
            model.repromptPassword = Self.masterPassword
            try #require(await model.submitRepromptPassword(for: item, store: store))
            guard case .environment(let note) = access.notesContent() else {
                Issue.record("Expected the verified environment")
                return
            }
            let detail = iOSEnvironmentActions(note: note, access: access, clipboardBanner: ClipboardBannerController())
            search.install(detail) { focusCount += 1 }
            let source = try #require(iOSEnvironmentSource(detail: access, editing: false))
            defer { source.close() }
            let first = try #require(detail.rows(matching: "HOST").first)
            #expect(first.value == nil)
            let stale = detail.handlers(for: first)
            stale.toggleReveal?()
            #expect(detail.rows(matching: "HOST").first?.value != nil)
            #expect(input.route(.find, owner: .vault) == .findVariable)
            input.find(owner: .textInput) { vaultCount += 1 }
            input.find(owner: .vault) { vaultCount += 1 }
            Self.moveDetail(
                item.id, newDetailAppearsFirst: newDetailAppearsFirst, viewModel: model, store: store
            )
            #expect(model.compactVaultPath == [item.id])
            #expect(model.selectedItemId == item.id)
            #expect(!model.isRevealed(item, store: store))
            #expect(source.text == nil)
            #expect(detail.rows(matching: "HOST").isEmpty)
            #expect(input.route(.find, owner: .vault) == nil)
            input.find(owner: .vault) { vaultCount += 1 }
            stale.copy()
            #expect(harness.pasteboard.string == nil)
        }
        #expect(focusCount == 3)
        #expect(vaultCount == 0)
        let previous = iOSVaultInput(store: store, model: model, compact: false, search: search)
        Self.selectRow(
            "github", replacing: item.id, newDetailAppearsFirst: newDetailAppearsFirst, viewModel: model, store: store
        )
        previous.find(owner: .vault) { vaultCount += 1 }
        let other = iOSVaultInput(store: store, model: model, compact: false, search: search)
        #expect(other.route(.find, owner: .vault) == .searchVault)
        other.find(owner: .vault) { vaultCount += 1 }
        #expect(focusCount == 3)
        #expect(vaultCount == 1)
        #expect(model.searchQuery == "Config")
    }

    @Test
    @MainActor
    func aReplacedNoteCannotRetargetAFindOrAnOldMenuAction() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        var item = iOSTestFixtures.secureNote(id: "config", name: "Config", notes: "HOST=old\nPORT=443")
        harness.engine.storedItems = [item]
        try store.reloadItemsFromSharedStorage()
        model.openVaultItemId = item.id
        model.openItemDetail(id: item.id)
        let search = iOSVariableSearch()
        func detail() throws -> iOSEnvironmentActions {
            let access = try #require(iOSDetailAccess(
                store: store, splitViewModel: model, item: item, showsVaultItem: true
            ))
            guard case .environment(let note) = access.notesContent() else { throw POSIXError(.EINVAL) }
            return iOSEnvironmentActions(note: note, access: access, clipboardBanner: ClipboardBannerController())
        }
        let old = try detail()
        let previous = iOSVaultInput(store: store, model: model, compact: false, search: search)
        var hits: [String] = []
        search.install(old) { hits.append("old") }
        let row = try #require(old.rows().first)
        old.handlers(for: row).toggleReveal?()
        item.notes = "HOST=new\nPORT=443"
        harness.engine.storedItems = [item]
        try store.reloadItemsFromSharedStorage()
        let replacement = try detail()
        let current = iOSVaultInput(store: store, model: model, compact: false, search: search)
        search.install(replacement) { hits.append("new") }
        search.remove(old.note)
        previous.find(owner: .vault) { hits.append("vault") }
        #expect(previous.beginImport() == nil)
        #expect(previous.paste(owner: .vault) {
            hits.append("paste")
            return []
        } == nil)
        #expect(old.rows(matching: "HOST").isEmpty)
        #expect(!old.copy(.all))
        #expect(replacement.rows().allSatisfy { $0.value == nil })
        current.find(owner: .vault) { hits.append("vault") }
        #expect(hits == ["new"])
        search.remove(replacement.note)
        current.find(owner: .vault) { hits.append("vault") }
        #expect(hits == ["new", "vault"])
        let interrupted = current.paste(owner: .vault) {
            model.openVaultItemId = nil
            return []
        }
        #expect(interrupted == nil)
        #expect(model.presentedEditorMode == nil)
        #expect(harness.pasteboard.string == nil)
    }
}
