import AppKit
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
@MainActor
struct VaultMenuTests {
    @Test
    func fileKeepsItsSystemItemAndCloseWhenRenamedOrRebuilt() {
        let root = NSMenu()
        let other = NSMenu(title: "Other")
        let unrelated = root.addItem(withTitle: "Other", action: nil, keyEquivalent: "")
        unrelated.submenu = other
        other.addItem(withTitle: "Other", action: nil, keyEquivalent: "n")
        let file = NSMenu(title: "Ablage")
        let original = root.addItem(withTitle: "Ablage", action: nil, keyEquivalent: "")
        original.submenu = file
        file.addItem(withTitle: "New Item", action: nil, keyEquivalent: "n")
        let folder = file.addItem(withTitle: "New Folder", action: nil, keyEquivalent: "N")
        folder.keyEquivalentModifierMask = [.command, .shift]
        let close = file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for _ in 0..<2 {
            file.title = "Ablage"
            VaultMenuTitle.apply(to: root)
            #expect(original.submenu === file)
            #expect(file.title == "Vault")
            #expect(other.title == "Other")
            #expect(file.items.last === close)
            #expect(root.items.count == 2)
        }
    }

    @Test
    func newItemFollowsTheCategoryAndEveryOtherSectionDefaultsToLogin() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let choices: [(VaultSidebarSection, String)] = [
            (.logins, "create-login"),
            (.apiCredentials, "create-api-credential"),
            (.cards, "create-card"),
            (.identities, "create-identity"),
            (.secureNotes, "create-secureNote"),
            (.sshKeys, "create-sshKey"),
            (.allItems, "create-login"),
            (.favorites, "create-login"),
            (.watchtower, "create-login"),
            (.trash, "create-login"),
            (.folder(id: "work"), "create-login"),
        ]
        #expect(VaultItemKind.allCases.count == 6)
        for (section, id) in choices {
            fixture.model.selectedSection = section
            menu.create()
            #expect(fixture.model.presentedEditorMode?.id == id)
            fixture.model.presentedEditorMode = nil
        }
        for kind in VaultItemKind.allCases {
            menu.create(kind)
            #expect(fixture.model.presentedEditorMode?.id == kind.mode.id)
            fixture.model.presentedEditorMode = nil
        }
    }

    @Test
    func mainScopeRejectsSheetsFocusLossAndAnOldWindowAfterLock() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        #expect(menu.target(id: nil) == nil)
        model.selectedSection = .cards
        menu.create()
        #expect(model.presentedEditorMode?.id == "create-card")
        menu.newFolder()
        #expect(!model.isNewFolderSheetPresented)
        model.presentedEditorMode = nil
        menu.newFolder()
        #expect(model.isNewFolderSheetPresented)
        menu.create(.identity)
        #expect(model.presentedEditorMode == nil)
        model.isNewFolderSheetPresented = false
        model.isGeneratorPresented = true
        #expect(!menu.isAvailable)
        model.isGeneratorPresented = false
        fixture.focused = false
        menu.create(.sshKey)
        #expect(model.presentedEditorMode == nil)
        #expect(!menu.isAvailable)
        fixture.focused = true
        try await fixture.store.lock()
        #expect(!menu.isAvailable)
        #expect(menu.target(id: "one") == nil)
        try await fixture.unlock()
        menu.create()
        #expect(model.presentedEditorMode == nil)
        #expect(fixture.menu.isAvailable)
    }

    @Test
    func sortClipboardAndSyncOnlyApplyToTheActiveVault() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        menu.sort(by: .name)
        #expect(fixture.model.itemListSort == VaultItemSort(key: .name, ascending: true))
        menu.sort(ascending: false)
        #expect(!fixture.model.itemListSort.ascending)
        menu.hideEmpty(false)
        #expect(!fixture.model.hidesEmptyCategories)
        _ = fixture.store.copySensitive("synthetic")
        let count = fixture.harness.engine.syncCallCount
        fixture.focused = false
        menu.sort(by: .mostUsed)
        menu.sort(ascending: true)
        menu.hideEmpty(true)
        menu.clearClipboard()
        await menu.sync()
        #expect(fixture.model.itemListSort == VaultItemSort(key: .name, ascending: false))
        #expect(!fixture.model.hidesEmptyCategories)
        #expect(fixture.harness.pasteboard.string(forType: .string) != nil)
        #expect(fixture.harness.engine.syncCallCount == count)
        fixture.focused = true
        menu.clearClipboard()
        await menu.sync()
        #expect(fixture.harness.pasteboard.string(forType: .string) == nil)
        #expect(fixture.harness.engine.syncCallCount == count + 1)
    }

    @Test
    func clickedRowHasItsOwnActionTargetAndCannotRetargetAnOldCommand() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        model.selectedItemId = "one"
        let other = try #require(menu.target(id: "two"))
        #expect(other.id == "two")
        menu.perform(.edit, on: other)
        #expect(model.presentedEditorMode?.id == "edit-two")
        model.presentedEditorMode = nil
        model.selectedItemId = "two"
        model.selectedItemId = "one"
        menu.perform(.edit, on: other)
        #expect(model.presentedEditorMode == nil)
        let selected = try #require(menu.target(id: "one"))
        model.searchQuery = "No such result"
        #expect(menu.target(id: "one") == nil)
        menu.perform(.largeType, on: selected)
        #expect(model.presentedLargeType(store: fixture.store) == nil)
        model.searchQuery = ""
        model.selectedSection = .watchtower
        #expect(menu.target(id: "one") == nil)
        model.selectedSection = .cards
        #expect(menu.target(id: "one") == nil)
    }

    @Test
    func largeTypeSelectsOnlyTheValidatedClickedRow() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        let target = try #require(menu.target(id: "two"))
        menu.perform(.largeType, on: target)
        #expect(fixture.model.selectedItemId == "two")
        #expect(fixture.model.presentedLargeType(store: fixture.store) != nil)
        fixture.model.selectedItemId = "one"
        menu.perform(.largeType, on: target)
        #expect(fixture.model.selectedItemId == "one")
        #expect(fixture.model.presentedLargeType(store: fixture.store) == nil)
    }

    @Test
    func aProtectedItemNeedsCurrentAuthorizationForDetailCommands() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        model.selectedItemId = "protected"
        let before = try #require(menu.target(id: "protected"))
        #expect(!before.permits(.edit))
        #expect(!before.permits(.website))
        #expect(!before.permits(.largeType))
        #expect(!before.permits(.move("work")))
        menu.perform(.edit, on: before)
        #expect(model.presentedEditorMode == nil)
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let item = try #require(model.selectedItem(in: fixture.store))
        #expect(await model.submitRepromptPassword(for: item, store: fixture.store))
        let after = try #require(menu.target(id: item.id))
        #expect(after.permits(.edit))
        #expect(after.permits(.website))
        #expect(after.permits(.largeType))
        menu.perform(.largeType, on: after)
        #expect(model.presentedLargeType(store: fixture.store) != nil)
        model.endDetailReveal()
        menu.perform(.largeType, on: after)
        #expect(model.presentedLargeType(store: fixture.store) == nil)
        var opened = false
        menu.perform(.website, on: after) { _ in opened = true }
        #expect(!opened)
    }

    @Test
    func currentWebsiteUsesOnlyWebLinksWithoutEmbeddedCredentials() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let target = try #require(menu.target(id: "one"))
        var opened: URL?
        menu.perform(.website, on: target) { opened = $0 }
        #expect(opened?.host == "one.example")
        for value in ["file:///tmp/path", "https://alice@example.com", "mailto:a@example.com", "https:///"] {
            let item = TestFixtures.login(id: "url", name: "URL", uri: value)
            #expect(VaultMenuTarget.website(for: item) == nil)
        }
    }

    @Test
    func staleAndConcurrentUpdatesCannotChangeTheWrongItem() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        let original = try #require(menu.target(id: "two"))
        let pending = menu.perform(.favorite, on: original)
        #expect(!menu.isAvailable)
        #expect(menu.canLock)
        fixture.focused = false
        await pending?.value
        fixture.focused = true
        #expect(!fixture.harness.engine.storedItems.contains(where: \.favorite))
        fixture.harness.engine.storedItems[1].revisionDate = "2026-12-23T11:00:00Z"
        _ = try await fixture.store.sync()
        menu.perform(.edit, on: original)
        #expect(fixture.model.presentedEditorMode == nil)
        let current = try #require(menu.target(id: "two"))
        await menu.perform(.favorite, on: current)?.value
        #expect(fixture.store.items.first { $0.id == "two" }?.favorite == true)
        #expect(fixture.store.items.first { $0.id == "one" }?.favorite == false)
        let favorite = try #require(menu.target(id: "two"))
        await menu.perform(.move("work"), on: favorite)?.value
        #expect(fixture.store.items.first { $0.id == "two" }?.folderId == "work")
        let moved = try #require(menu.target(id: "two"))
        await menu.perform(.move("gone"), on: moved)?.value
        #expect(fixture.store.items.first { $0.id == "two" }?.folderId == "work")
        await menu.perform(.move(nil), on: moved)?.value
        #expect(fixture.store.items.first { $0.id == "two" }?.folderId == nil)
    }

    @Test
    func trashRequestsAreCancellableBoundToTheRowAndConsumedOnce() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        let target = try #require(menu.target(id: "two"))
        menu.perform(.trash, on: target)
        let canceled = try #require(menu.state.pending)
        menu.cancel(canceled)
        menu.perform(.trash, on: target)
        let confirmed = try #require(menu.state.pending)
        menu.cancel(canceled)
        #expect(menu.confirm(canceled) == nil)
        #expect(fixture.store.items.contains { $0.id == "two" })
        let task = try #require(menu.confirm(confirmed))
        #expect(menu.confirm(confirmed) == nil)
        await task.value
        #expect(fixture.store.deletedItems.contains { $0.id == "two" })
        #expect(fixture.model.selectedItemId == "one")
        menu.go(to: .trash)
        let trashed = try #require(menu.target(id: "two"))
        #expect(!trashed.permits(.edit))
        #expect(!trashed.permits(.favorite))
        #expect(!trashed.permits(.trash))
        #expect(trashed.permits(.restore))
        #expect(trashed.permits(.delete))
        menu.perform(.delete, on: trashed)
        let deletion = try #require(menu.state.pending)
        menu.cancel(deletion)
        #expect(menu.confirm(deletion) == nil)
        await menu.perform(.restore, on: trashed)?.value
        #expect(fixture.store.items.contains { $0.id == "two" })
    }

    @Test
    func anApprovedRequestWaitsForItsOwnWindowAndDispatchesExactlyOnce() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let gate = TrashMoveGate()
        gate.open()
        fixture.harness.engine.trashMoveGate = gate
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        let target = try #require(menu.target(id: "one"))
        menu.perform(.trash, on: target)
        let prompt = try #require(menu.state.pending)
        fixture.focused = false
        #expect(menu.confirm(prompt) == nil)
        #expect(menu.resumeConfirmation() == nil)
        #expect(gate.enteredCount == 0)
        fixture.focused = true
        let task = try #require(menu.resumeConfirmation())
        #expect(menu.confirm(prompt) == nil)
        #expect(menu.resumeConfirmation() == nil)
        await task.value
        #expect(gate.enteredCount == 1)
        #expect(fixture.store.deletedItems.contains { $0.id == "one" })
    }

    @Test
    func aDismissalOrSelectionChangeInvalidatesDeferredConsent() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        let target = try #require(menu.target(id: "one"))
        menu.perform(.trash, on: target)
        let canceled = try #require(menu.state.pending)
        fixture.focused = false
        #expect(menu.confirm(canceled) == nil)
        menu.cancel(canceled)
        fixture.focused = true
        menu.perform(.trash, on: target)
        let replacement = try #require(menu.state.pending)
        #expect(menu.resumeConfirmation() == nil)
        fixture.focused = false
        #expect(menu.confirm(replacement) == nil)
        fixture.model.selectedItemId = "two"
        fixture.focused = true
        #expect(menu.resumeConfirmation() == nil)
        #expect(menu.state.pending == nil)
        #expect(fixture.store.items.contains { $0.id == "one" })
    }

    @Test
    func unchangedOrAbsentRevisionCannotRetargetAnOldMenu() async throws {
        for revision in [String?.none, "2026-12-24T09:00:00Z"] {
            let fixture = try await Fixture()
            defer { fixture.cleanup() }
            fixture.model.selectedItemId = "one"
            fixture.harness.engine.storedItems[0].revisionDate = revision
            _ = try await fixture.store.sync()
            let menu = fixture.menu
            let target = try #require(menu.target(id: "one"))
            let original = fixture.harness.engine.storedItems[0]
            let session = fixture.store.sessionEpoch
            menu.perform(.trash, on: target)
            let request = try #require(menu.state.pending)
            #expect(menu.title(for: request) != nil)

            var replacement = TestFixtures.login(id: "one", name: "Replacement", uri: "https://other.example")
            replacement.login?.password = UUID().uuidString
            replacement.revisionDate = revision
            fixture.harness.engine.storedItems[0] = replacement
            _ = try await fixture.store.sync()
            #expect(fixture.store.sessionEpoch == session)
            #expect(menu.state.pending == nil)
            #expect(menu.title(for: request) == nil)
            #expect(menu.confirm(request) == nil)
            var opened = false
            menu.perform(.website, on: target) { _ in opened = true }
            menu.perform(.edit, on: target)
            menu.perform(.largeType, on: target)
            await menu.perform(.favorite, on: target)?.value
            #expect(!opened)
            #expect(fixture.model.presentedEditorMode == nil)
            #expect(fixture.model.presentedLargeType(store: fixture.store) == nil)
            #expect(fixture.store.items.first { $0.id == "one" }?.favorite == false)

            let current = try #require(menu.target(id: "one"))
            menu.perform(.website, on: current) { _ in opened = true }
            #expect(opened)
            fixture.harness.engine.storedItems[0] = original
            _ = try await fixture.store.sync()
            menu.perform(.trash, on: target)
            #expect(menu.state.pending == nil)
        }
    }

    @Test
    func aTrashOnlyRefreshVoidsAnApprovedDeletionBeforeFocusReturns() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedSection = .trash
        let target = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: target)
        let request = try #require(menu.state.pending)
        fixture.focused = false
        #expect(menu.confirm(request) == nil)
        fixture.harness.engine.storedItems[3].name = "Replacement"
        _ = try await fixture.store.sync()
        fixture.focused = true
        #expect(menu.resumeConfirmation() == nil)
        #expect(menu.title(for: request) == nil)
        #expect(menu.state.pending == nil)
        menu.perform(.delete, on: target)
        #expect(menu.state.pending == nil)
        let current = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: current)
        let next = try #require(menu.state.pending)
        #expect(menu.confirm(request) == nil)
        #expect(menu.state.pending == next)
        menu.cancel(next)
        #expect(fixture.store.deletedItems.contains { $0.id == "discarded" })
    }

    @Test
    func anAuthorizedMenuCannotGrantAccessToAReplacementWithTheSameRevision() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        model.selectedItemId = "protected"
        let item = try #require(model.selectedItem(in: fixture.store))
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        #expect(await model.submitRepromptPassword(for: item, store: fixture.store))
        let prior = try #require(menu.target(id: "protected"))
        #expect(prior.permits(.website))
        menu.perform(.largeType, on: prior)
        #expect(model.presentedLargeType(store: fixture.store) != nil)
        fixture.harness.engine.storedItems[2].login?.password = UUID().uuidString
        _ = try await fixture.store.sync()
        #expect(model.presentedLargeType(store: fixture.store) == nil)
        let replacement = try #require(model.selectedItem(in: fixture.store))
        #expect(!model.isRevealed(replacement, store: fixture.store))
        let current = try #require(menu.target(id: replacement.id))
        #expect(!current.permits(.edit))
        #expect(!current.permits(.website))
        menu.perform(.largeType, on: prior)
        #expect(model.presentedLargeType(store: fixture.store) == nil)
        model.repromptPassword = fixture.harness.engine.expectedMasterPassword
        #expect(await model.submitRepromptPassword(for: replacement, store: fixture.store))
        menu.perform(.edit, on: prior)
        #expect(model.presentedEditorMode == nil)
        let authorized = try #require(menu.target(id: replacement.id))
        #expect(authorized.permits(.edit))
    }

    @Test
    func nonItemStateKeepsTargetsAndARefreshDoesNotCancelAccountConsent() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let target = try #require(menu.target(id: "one"))
        menu.sort(by: .name)
        menu.hideEmpty(false)
        fixture.store.recordUserActivity()
        menu.perform(.edit, on: target)
        #expect(fixture.model.presentedEditorMode?.id == "edit-one")
        fixture.model.presentedEditorMode = nil
        menu.requestSignOut()
        let signOut = try #require(menu.state.pending)
        fixture.harness.engine.storedItems[1].name = "Replacement"
        _ = try await fixture.store.sync()
        #expect(menu.title(for: signOut) != nil)
        menu.cancel(signOut)
    }

    @Test
    func aTargetCannotBeUsedByAnotherStoreWithEquivalentItems() async throws {
        let first = try await Fixture()
        defer { first.cleanup() }
        let second = try await Fixture()
        defer { second.cleanup() }
        let target = try #require(first.menu.target(id: "one"))
        second.menu.perform(.edit, on: target)
        #expect(second.model.presentedEditorMode == nil)
    }

    @Test
    func pendingDeletionCannotCrossSessionsSelectionOrRevisions() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedSection = .trash
        let old = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: old)
        let stale = try #require(menu.state.pending)
        fixture.model.selectedItemId = "discarded"
        #expect(menu.confirm(stale) == nil)
        let current = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: current)
        let changed = try #require(menu.state.pending)
        fixture.harness.engine.storedItems[3].revisionDate = "2026-12-23T12:00:00Z"
        _ = try await fixture.store.sync()
        #expect(menu.confirm(changed) == nil)
        let next = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: next)
        let queued = try #require(menu.state.pending)
        try await fixture.store.lock()
        try await fixture.unlock()
        #expect(menu.confirm(queued) == nil)
        #expect(fixture.store.deletedItems.contains { $0.id == "discarded" })
        let fresh = fixture.menu
        let target = try #require(fresh.target(id: "discarded"))
        fresh.perform(.delete, on: target)
        let deleteOnce = try #require(fresh.state.pending)
        await fresh.confirm(deleteOnce)?.value
        #expect(!fixture.store.deletedItems.contains { $0.id == "discarded" })
    }

    @Test
    func goToFindAndSignOutUseTheCurrentWindowAndStore() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        model.selectedItemId = "one"
        model.searchQuery = "First"
        menu.go(to: .folder(id: "gone"))
        #expect(model.selectedItemId == "one")
        menu.go(to: .folder(id: "work"))
        #expect(model.selectedSection == .folder(id: "work"))
        #expect(model.selectedItemId == nil)
        #expect(model.searchQuery.isEmpty)
        menu.find()
        #expect(model.searchFocusRequestToken == 1)
        menu.requestSignOut()
        let first = try #require(menu.state.pending)
        menu.cancel(first)
        #expect(fixture.store.status == .unlocked)
        menu.requestSignOut()
        let second = try #require(menu.state.pending)
        await menu.confirm(second)?.value
        #expect(fixture.store.status == .signedOut)
    }

    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model: VaultSplitViewModel
        let suite: String
        var focused = true
        var store: VaultStore { harness.store }

        var menu: VaultMenuContext {
            VaultMenuContext(store: store, model: model, state: VaultMenuState()) { [weak self] in
                self?.focused == true
            }
        }

        init() async throws {
            let suiteName = "VaultMenuTests.\(UUID().uuidString)"
            suite = suiteName
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            model = VaultSplitViewModel(userDefaults: defaults)
            var gated = TestFixtures.login(id: "protected", name: "Protected", uri: "https://example.com")
            gated.reprompt = 1
            harness.engine.storedItems = [
                TestFixtures.login(id: "one", name: "First", uri: "https://one.example"),
                TestFixtures.login(id: "two", name: "Second"),
                gated,
                TestFixtures.login(id: "discarded", name: "Discarded", deletedDate: "2026-12-20T00:00:00Z"),
            ]
            harness.engine.storedFolders = [
                FfiVaultFolder(id: "work", name: "Work", creationDate: nil, revisionDate: nil),
            ]
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid",
                email: "test@example.invalid",
                masterPassword: harness.engine.expectedMasterPassword
            )
        }

        func unlock() async throws {
            try await store.unlockWithPassword(harness.engine.expectedMasterPassword)
        }

        func cleanup() {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            harness.cleanup()
        }
    }
}
