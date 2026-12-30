import Foundation
import LocalAuthentication
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSRepromptSyncTests {
    private func signedIn(_ item: FfiVaultItem) async throws -> iOSTestStoreHarness {
        let harness = iOSTestStoreHarness.make()
        var protected = item
        protected.reprompt = 1
        harness.engine.storedItems = [protected, iOSTestFixtures.login(id: "other", name: "Other")]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.invalid",
            masterPassword: UUID().uuidString
        )
        return harness
    }

    private func noteAccess(in store: VaultStore, model: VaultSplitViewModel) throws -> iOSDetailAccess {
        let access = iOSDetailAccess(store: store, splitViewModel: model, itemId: "note", showsVaultItem: true)
        return try #require(access)
    }

    private func verify(_ access: iOSDetailAccess, in harness: iOSTestStoreHarness) async throws {
        let item = try #require(access.item)
        access.splitViewModel.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await access.splitViewModel.submitRepromptPassword(for: item, store: harness.store)
        try #require(verified)
    }

    enum NoteChange: CaseIterable, Equatable, Sendable {
        case lock, signOut, splitSelection, navigation, leaveDetail, hideDetail
        case replacement, removeAndRecreate, favorite, folder
    }

    private func apply(
        _ change: NoteChange,
        to actions: iOSEnvironmentActions,
        in harness: iOSTestStoreHarness
    ) async throws {
        let store = harness.store
        let model = actions.access.splitViewModel
        let id = actions.access.scope.target.version.itemId
        switch change {
        case .lock:
            try await store.lock()
            #expect(actions.rows().isEmpty)
            #expect(!actions.copy(.all))
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        case .signOut:
            let items = harness.engine.storedItems
            try await store.signOut()
            #expect(actions.rows().isEmpty)
            #expect(!actions.copy(.all))
            harness.engine.storedItems = items
            _ = try await store.signIn(
                baseUrl: "https://vault.example", email: "other@example.invalid", masterPassword: UUID().uuidString
            )
        case .splitSelection:
            model.openVaultItemId = "other"
            #expect(actions.rows().isEmpty)
            model.openItemDetail(id: "other")
            model.openVaultItemId = id
            model.openItemDetail(id: id)
        case .navigation:
            model.openVaultItemId = "other"
            model.openVaultItemId = id
        case .leaveDetail:
            model.leaveItemDetail(id: id, store: store)
            model.openItemDetail(id: id)
        case .hideDetail:
            model.hideItemDetail(id: id, store: store)
        case .replacement:
            harness.engine.storedItems[0].notes = "HOST=replaced\nHOST=next"
            _ = try await store.sync()
        case .removeAndRecreate:
            let removed = harness.engine.storedItems.removeFirst()
            try store.reloadItemsFromSharedStorage()
            harness.engine.storedItems.insert(removed, at: 0)
            try store.reloadItemsFromSharedStorage()
        case .favorite:
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .folder:
            harness.engine.storedItems[0].folderId = "folder"
            try store.reloadItemsFromSharedStorage()
        }
    }

    @Test(arguments: NoteChange.allCases)
    func retainedVariableControlsCannotActAfterTheNoteChanges(_ change: NoteChange) async throws {
        var item = iOSTestFixtures.secureNote(id: "note", name: "Project", notes: "HOST=first\nHOST=second")
        item.revisionDate = "2026-12-27T00:00:00Z"
        let harness = try await signedIn(item)
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let banner = ClipboardBannerController()
        model.openVaultItemId = item.id
        model.openItemDetail(id: item.id)
        let original = try noteAccess(in: store, model: model)
        let protected = try #require(original.item)
        #expect(original.notesContent() == nil)
        #expect(iOSVaultRowAppearance.subtitle(of: protected) == nil)
        let suppressed = iOSVaultRowAppearance.quickSecret(for: protected) == nil
        #expect(suppressed)
        model.searchQuery = "HOST"
        #expect(model.filteredItems(in: store).isEmpty)
        try await verify(original, in: harness)
        guard case .environment(let note) = original.notesContent() else {
            Issue.record("Expected a verified environment")
            return
        }
        let actions = iOSEnvironmentActions(note: note, access: original, clipboardBanner: banner)
        let row = try #require(actions.rows().last)
        let handlers = actions.handlers(for: row)
        let menu = iOSDetailRowMenu(variableIsRevealed: false)
        handlers.perform(.reveal, menu: menu, access: original.scope) { _ in Issue.record("Unexpected URL") }
        let oneRevealed = actions.rows().map(\.value) == [nil, "second"]
        #expect(oneRevealed)
        try await apply(change, to: actions, in: harness)
        let current = try noteAccess(in: store, model: model)
        if change == .favorite || change == .folder {
            #expect(current.canReadFields)
        } else {
            #expect(!current.canReadFields)
            #expect(current.notesContent() == nil)
            try await verify(current, in: harness)
        }
        guard case .environment(let fresh) = current.notesContent() else {
            Issue.record("Expected a new environment after verification")
            return
        }
        let count = harness.pasteboard.changeCount
        #expect(!actions.isAvailable)
        #expect(actions.rows(matching: "host").isEmpty)
        #expect(!actions.copy(.all))
        for action in menu.actions {
            handlers.perform(action, menu: menu, access: current.scope) { _ in Issue.record("Unexpected URL") }
        }
        #expect(original.notesContent() == nil)
        #expect(note.rows.isEmpty)
        #expect(!banner.isVisible)
        #expect(harness.pasteboard.changeCount == count)
        #expect(fresh.rows.count == 2)
        #expect(fresh.rows.allSatisfy { $0.value == nil })
        let available = iOSEnvironmentActions(note: fresh, access: current, clipboardBanner: banner)
        #expect(available.copy(.value(1)))
        let latest = harness.pasteboard.string == (change == .replacement ? "replaced" : "first")
        #expect(latest)
    }

    @Test
    func metadataPreservesApprovalButExpiresRowsMenusAndConfirmations() async throws {
        let harness = try await signedIn(iOSTestFixtures.login(id: "one", name: "First"))
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.openItemDetail(id: "one")
        let item = try #require(store.items.first)
        let before = try #require(VaultDetailAccess(store: store, model: model, item: item))
        #expect(!before.canReadFields)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: item, store: store)
        #expect(verified)
        let open = try #require(before.largeTypeAction("password"))
        model.requestTrash(item, from: .detail, store: store)
        let request = try #require(model.trashTarget)
        harness.engine.storedItems[1].name = "Unrelated"
        try store.reloadItemsFromSharedStorage()
        #expect(before.canReadFields)
        #expect(model.isCurrent(request, store: store))
        harness.engine.storedItems[0].folderId = "work"
        try store.reloadItemsFromSharedStorage()
        #expect(!before.isCurrent)
        #expect(!model.isCurrent(request, store: store))
        #expect(model.confirmTrash(request, store: store) == nil)
        harness.engine.storedItems[0].folderId = nil
        try store.reloadItemsFromSharedStorage()
        #expect(!before.canReadFields)
        open()
        let staleMenuOpened = model.presentedLargeType(store: store) != nil
        let approved = model.isRevealed(item, store: store)
        #expect(!staleMenuOpened)
        #expect(approved)
        let fresh = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let current = try #require(fresh.largeTypeAction("password"))
        current()
        let opened = model.presentedLargeType(store: store) != nil
        #expect(opened)
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let dismissed = model.presentedLargeType(store: store) == nil
        #expect(dismissed)
        #expect(store.deletedItems.isEmpty)
        #expect(harness.engine.verifyMasterPasswordCallCount == 1)
    }

    @Test
    func updatedNotesAndHiddenFieldsCannotExposePreviousReadActions() async throws {
        var note = iOSTestFixtures.login(id: "note", name: "Settings")
        note.cipherType = .secureNote
        note.login = nil
        note.secureNote = FfiVaultSecureNote(noteType: 0)
        note.notes = "VALUE=é"
        note.fields = [FfiVaultField(name: "Hidden", fieldType: .hidden, value: "é", linkedId: nil)]
        let harness = try await signedIn(note)
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.openItemDetail(id: "note")
        for changeBody in [true, false] {
            let item = try #require(store.items.first)
            model.repromptPassword = harness.engine.expectedMasterPassword
            let verified = await model.submitRepromptPassword(for: item, store: store)
            #expect(verified)
            let current = try #require(VaultDetailAccess(store: store, model: model, item: item))
            #expect(current.canReadFields)
            if changeBody {
                harness.engine.storedItems[0].notes = "VALUE=e\u{301}"
            } else {
                harness.engine.storedItems[0].fields[0].value = "e\u{301}"
            }
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
            let replacement = try #require(store.items.first)
            let updated = try #require(VaultDetailAccess(store: store, model: model, item: replacement))
            #expect(!current.canReadFields)
            #expect(!updated.canReadFields)
            let absent = model.revealedItem(replacement, store: store) == nil
            #expect(absent)
            let quickCopyDisabled = iOSVaultRowAppearance.quickSecret(for: replacement) == nil
            #expect(quickCopyDisabled)
            let masked = iOSVaultRowAppearance.subtitle(of: replacement) == nil
            let copied = model.copySecret("sample", of: item, store: store)
            let untouched = harness.pasteboard.string == nil
            #expect(masked)
            #expect(!copied)
            #expect(untouched)
        }
    }

    @Test
    func staleFieldRowsHaveNoDisplayOrAccessibilityValueAndIgnoreTheirMenuCallbacks() async throws {
        let harness = try await signedIn(iOSTestFixtures.login(id: "one", name: "First"))
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.openItemDetail(id: "one")
        let store = harness.store
        let item = try #require(store.items.first)
        let access = try #require(VaultDetailAccess(store: store, model: model, item: item))
        let hidden = iOSDetailRowMenu(value: "sample", isSecret: true, isRevealed: false)
        let shown = iOSDetailRowMenu(value: "sample", isSecret: true, isRevealed: true, offersLargeType: true)
        let link = iOSDetailRowMenu(kind: .link, value: "https://example.invalid")
        var calls = 0
        let handlers = iOSDetailRowMenuHandlers(
            copy: { calls += 1 },
            toggleReveal: { calls += 1 },
            showInLargeType: { calls += 1 }
        )
        func performAll() {
            for action in shown.actions {
                handlers.perform(action, menu: shown, access: access) { _ in calls += 1 }
            }
            handlers.perform(.open, menu: link, access: access) { _ in calls += 1 }
        }
        func hasValue(_ menu: iOSDetailRowMenu) -> Bool {
            menu.visibleValue(menu.value, access: access) != nil
        }
        performAll()
        #expect(calls == 0)
        let masked = !hasValue(shown)
        #expect(masked)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        #expect(approved)
        let maskedAfterApproval = !hasValue(hidden)
        let revealedAfterApproval = hasValue(shown)
        #expect(maskedAfterApproval)
        #expect(revealedAfterApproval)
        performAll()
        #expect(calls == 4)
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let stale = !hasValue(shown)
        #expect(stale)
        performAll()
        #expect(calls == 4)
        let empty = harness.pasteboard.string == nil
        #expect(empty)
    }

    @Test
    func anEqualRevisionCannotProveAHiddenPrivateKeyIsUnchanged() async throws {
        var item = iOSTestFixtures.sshKey(id: "ssh", name: "Key")
        item.revisionDate = "2026-12-27T00:00:00Z"
        let harness = try await signedIn(item)
        defer { harness.cleanup() }
        harness.engine.storedSshPrivateKeys = ["ssh": UUID().uuidString]
        let model = VaultSplitViewModel()
        model.openItemDetail(id: "ssh")
        let store = harness.store
        let original = try #require(store.items.first)
        let banner = ClipboardBannerController()
        let previous = iOSSshKeyActions(
            store: store, splitViewModel: model, clipboardBanner: banner, item: original
        )
        model.repromptPassword = harness.engine.expectedMasterPassword
        let first = await model.submitRepromptPassword(for: original, store: store)
        #expect(first)
        let revealed = await previous.revealPrivateKey()
        #expect(revealed)
        harness.engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        try store.reloadItemsFromSharedStorage()
        let hidden = previous.revealedPrivateKey == nil && !model.isRevealed(original, store: store)
        #expect(hidden)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let fresh = await model.submitRepromptPassword(for: original, store: store)
        #expect(fresh)
        await previous.copyPrivateKeyWithoutRevealing()
        previous.copyFingerprint()
        #expect(!banner.isVisible)
        let empty = harness.pasteboard.string == nil
        #expect(empty)
        let current = iOSSshKeyActions(
            store: store, splitViewModel: model, clipboardBanner: banner, item: original
        )
        let accessible = await current.revealPrivateKey()
        #expect(accessible)
    }

    @Test
    func anOldBiometricCallbackCannotPromptForAReplacement() async throws {
        let harness = try await signedIn(iOSTestFixtures.login(id: "one", name: "First"))
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.openItemDetail(id: "one")
        let store = harness.store
        let original = try #require(store.items.first)
        let action = iOSRepromptBiometricAction(
            store: store, splitViewModel: model, item: original, biometryType: .faceID
        )
        let deadline = ContinuousClock.now + .seconds(10)
        while !store.canVerifyWithBiometrics {
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(action.offer != nil)
        harness.engine.storedItems[0].name = "Changed"
        try store.reloadItemsFromSharedStorage()
        harness.engine.storedItems[0] = original
        try store.reloadItemsFromSharedStorage()
        #expect(action.offer == nil)
        #expect(!(await action.run()))
        #expect(harness.keychainBackend.biometryOnlyReadReasons.isEmpty)
        let revealed = model.isRevealed(original, store: store)
        #expect(!revealed)
    }
}
