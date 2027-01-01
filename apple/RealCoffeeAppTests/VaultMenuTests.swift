import AppKit
import RealCoffeeKit
import SwiftUI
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
            (.environments, "create-secureNote"),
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

    private func passwordHistoryWindow(for menu: VaultMenuContext, in fixture: Fixture) throws -> NSWindow {
        let engine = fixture.harness.engine
        for index in [0, 2] {
            engine.storedItems[index].passwordHistory = [
                FfiVaultPasswordHistory(password: UUID().uuidString, lastUsedDate: nil),
            ]
        }
        try menu.store.reloadItemsFromSharedStorage()
        return menuWindow(for: menu)
    }

    private func menuWindow(for menu: VaultMenuContext) -> NSWindow {
        menu.model.bindNavigation(to: menu.store)
        menu.model.presentation.menuState = menu.state
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(menu.state.marker)
        return window
    }

    private func mountHistory(_ menu: VaultMenuContext, scroll: @escaping @MainActor () -> Void) throws {
        let id = try #require(menu.model.selectedItemId)
        let detail = try #require(menu.model.detailTarget(for: id, store: menu.store))
        menu.state.passwordHistory = .init(id: UUID(), target: detail, scroll: scroll)
    }

    @Test
    func passwordHistoryUsesOnlyTheAuthorizedMountedSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = menu.model
        let window = try passwordHistoryWindow(for: menu, in: fixture)
        defer { window.close() }
        let copies = fixture.harness.pasteboard.changeCount
        var scrolls = 0
        model.selectedItemId = "one"
        let selected = try #require(menu.target(id: model.selectedItemId))
        #expect(menu.passwordHistoryAction(on: selected) == nil)
        try mountHistory(menu) { scrolls += 1 }
        let clicked = try #require(menu.rowTarget(for: ["one"]))
        menu.passwordHistoryAction(on: selected)?()
        menu.passwordHistoryAction(on: clicked)?()
        #expect(scrolls == 2)
        #expect(menu.passwordHistoryAction(on: menu.rowTarget(for: ["protected"])) == nil)
        #expect(menu.passwordHistoryAction(on: menu.rowTarget(for: ["two"])) == nil)
        #expect(model.selectedItemId == "one")
        let previous = try #require(menu.passwordHistoryAction(on: clicked))
        menu.itemSelection(for: model.filteredItems(in: menu.store)).wrappedValue = ["one", "two"]
        #expect(menu.passwordHistoryAction(on: selected) == nil)
        previous()
        #expect(model.listSelection.ids == ["one", "two"])
        model.selectedItemId = "two"
        try mountHistory(menu) { scrolls += 1 }
        #expect(menu.passwordHistoryAction(on: menu.target(id: "two")) == nil)
        model.selectedItemId = "protected"
        try mountHistory(menu) { scrolls += 1 }
        let gated = try #require(menu.target(id: model.selectedItemId))
        #expect(menu.passwordHistoryAction(on: gated) == nil)
        #expect(menu.passwordHistoryAction(on: menu.rowTarget(for: ["one"])) == nil)
        #expect(model.selectedItemId == "protected")
        try await fixture.verifySelected()
        #expect(menu.passwordHistoryAction(on: gated) == nil)
        let verified = try #require(menu.passwordHistoryAction(on: menu.target(id: "protected")))
        let other = try #require(menu.rowTarget(for: ["one"]))
        try #require(other.authorized)
        #expect(menu.passwordHistoryAction(on: other) == nil)
        verified()
        #expect(scrolls == 3)
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.repromptGate = gate
        let checking = Task { try await fixture.verifySelected() }
        try await gate.waitUntilEntered()
        #expect(menu.passwordHistoryAction(on: menu.target(id: "protected")) == nil)
        verified()
        gate.open()
        try await checking.value
        model.endDetailReveal()
        verified()
        #expect(menu.passwordHistoryAction(on: menu.target(id: "protected")) == nil)
        #expect(scrolls == 3)
        #expect(!menu.canNavigate(.back))
        #expect(model.presentation.primary == nil)
        #expect(menu.state.copyNotice == nil)
        #expect(fixture.harness.pasteboard.changeCount == copies)
    }

    @Test
    func passwordHistoryRechecksTheActiveWindowAndPresentationAtDispatch() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = menu.model
        let window = try passwordHistoryWindow(for: menu, in: fixture)
        defer { window.close() }
        model.selectedItemId = "one"
        var scrolls = 0
        try mountHistory(menu) { scrolls += 1 }
        let target = try #require(menu.target(id: model.selectedItemId))
        let beforeResigning = try #require(menu.passwordHistoryAction(on: target))
        fixture.focused = false
        #expect(menu.passwordHistoryAction(on: target) == nil)
        beforeResigning()
        menu.mainWindowResigned()
        fixture.focused = true
        beforeResigning()
        let text = NSTextView(frame: .zero)
        window.contentView?.addSubview(text)
        let beforeEditing = try #require(menu.passwordHistoryAction(on: target))
        try #require(window.makeFirstResponder(text))
        #expect(menu.passwordHistoryAction(on: target) == nil)
        beforeEditing()
        try #require(window.makeFirstResponder(nil))
        let action = try #require(menu.passwordHistoryAction(on: target))
        let other = fixture.menu
        model.presentation.menuState = other.state
        #expect(menu.passwordHistoryAction(on: target) == nil)
        action()
        model.presentation.menuState = menu.state
        model.isGeneratorPresented = true
        #expect(menu.passwordHistoryAction(on: target) == nil)
        action()
        model.isGeneratorPresented = false
        menu.requestSignOut()
        let prompt = try #require(menu.state.pending)
        #expect(menu.passwordHistoryAction(on: target) == nil)
        action()
        menu.cancel(prompt)
        menu.create()
        #expect(menu.passwordHistoryAction(on: target) == nil)
        action()
        model.presentedEditorMode = nil
        action()
        let attached = try #require(menu.passwordHistoryAction(on: target))
        menu.state.marker.removeFromSuperview()
        #expect(menu.passwordHistoryAction(on: target) == nil)
        attached()
        #expect(model.selectedItemId == "one")
        #expect(scrolls == 0)
    }

    @Test
    func delayedPasswordHistoryCannotFollowNavigationPublicationOrLock() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = menu.model
        let store = menu.store
        let window = try passwordHistoryWindow(for: menu, in: fixture)
        defer { window.close() }
        model.selectedItemId = "one"
        var scrolls = 0
        func mount() throws -> @MainActor () -> Void {
            try mountHistory(menu) { scrolls += 1 }
            return try #require(menu.passwordHistoryAction(on: menu.target(id: model.selectedItemId)))
        }
        let detached = try mount()
        menu.state.passwordHistory = nil
        detached()
        let hidden = try mount()
        detached()
        menu.toggleDetails?()
        #expect(!model.presentation.showsDetails)
        #expect(menu.passwordHistoryAction(on: menu.target(id: "one")) == nil)
        hidden()
        menu.toggleDetails?()
        let beforeNavigation = try mount()
        hidden()
        menu.go(to: .logins)
        beforeNavigation()
        #expect(model.selectedItemId == nil)
        menu.navigate(.back)
        #expect(model.selectedItemId == "one")
        let beforePublication = try mount()
        beforeNavigation()
        fixture.harness.engine.storedItems[0].passwordHistory = [
            FfiVaultPasswordHistory(password: UUID().uuidString, lastUsedDate: nil),
        ]
        try store.reloadItemsFromSharedStorage()
        beforePublication()
        #expect(menu.passwordHistoryAction(on: menu.target(id: "one")) == nil)
        let beforeLock = try mount()
        beforePublication()
        try await store.lock()
        beforeLock()
        try await fixture.unlock()
        model.bindNavigation(to: store)
        model.selectedItemId = "one"
        let fresh = VaultMenuContext(store: store, model: model, state: menu.state) { true }
        try mountHistory(fresh) { scrolls += 1 }
        beforeLock()
        #expect(menu.passwordHistoryAction(on: fresh.target(id: "one")) == nil)
        #expect(scrolls == 0)
        fresh.passwordHistoryAction(on: fresh.target(id: "one"))?()
        #expect(scrolls == 1)
    }

    @Test(arguments: [true, false])
    func returningFromAnotherMenuOwnerExpiresDetailAndHistoryCommands(largeType: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = menu.model
        let window = try passwordHistoryWindow(for: menu, in: fixture)
        defer { window.close() }
        model.selectedItemId = "one"
        var scrolls = 0
        try mountHistory(menu) { scrolls += 1 }
        let target = try #require(menu.target(id: "one"))
        let history = try #require(menu.passwordHistoryAction(on: target))
        let details = try #require(menu.toggleDetails)
        let focus = menu.state.focusRevision
        if largeType {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                styleMask: .borderless, backing: .buffered, defer: false
            )
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            menu.perform(.largeType, on: target)
            try #require(model.largeTypePage(store: menu.store) != nil)
            model.presentation.largeTypePanel = panel
            fixture.focused = false
            menu.mainWindowResigned()
            menu.otherWindowFocused(panel)
            model.dismissLargeType()
            model.presentation.largeTypePanel = nil
            fixture.focused = true
        } else {
            let other = fixture.menu
            model.presentation.menuState = other.state
            model.presentation.menuState = menu.state
        }
        #expect(menu.state.focusRevision == focus)
        history()
        details()
        #expect(scrolls == 0)
        #expect(model.presentation.showsDetails)
        let current = try #require(menu.target(id: "one"))
        let freshHistory = try #require(menu.passwordHistoryAction(on: current))
        freshHistory()
        #expect(scrolls == 1)
        let freshDetails = try #require(menu.toggleDetails)
        freshDetails()
        #expect(!model.presentation.showsDetails)
    }

    @Test
    func groupingKeepsTheCurrentViewportWhileSyncIsInFlight() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = menu.model
        let window = menuWindow(for: menu)
        defer { window.close() }
        let viewport = model.navigation.viewport
        let binding = menu.groupByTypeBinding
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.holdNextEditorSnapshot(at: gate)
        let sync = Task { try await menu.store.sync() }
        try await gate.waitUntilEntered()
        #expect(menu.store.syncInProgress)
        #expect(!menu.canGroupByType)
        binding.wrappedValue = true
        #expect(!model.groupsByType)
        #expect(model.navigation.viewport === viewport)
        gate.open()
        _ = try await sync.value
        #expect(menu.canGroupByType)
        menu.groupByTypeBinding.wrappedValue = true
        #expect(model.groupsByType)
        #expect(model.navigation.viewport !== viewport)
    }

    @Test
    func detailsCommandExpiresWhenTheSameWindowRegainsFocus() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let window = menuWindow(for: menu)
        defer { window.close() }
        menu.model.selectedItemId = "one"
        let text = NSTextView(frame: .zero)
        window.contentView?.addSubview(text)
        try #require(window.makeFirstResponder(text))

        for visible in [true, false] {
            let stale = try #require(menu.toggleDetails)
            fixture.focused = false
            menu.mainWindowResigned()
            fixture.focused = true
            stale()
            #expect(menu.model.presentation.showsDetails == visible)
            let fresh = try #require(menu.toggleDetails)
            fresh()
            #expect(menu.model.presentation.showsDetails == !visible)
            #expect(menu.model.selectedItemId == "one")
        }
    }

    @Test
    func detailsCommandBelongsToTheFocusedWindowAndCurrentSelection() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu
        model.bindNavigation(to: fixture.store)
        model.selectedItemId = "one"
        #expect(menu.detailsTitle == "Hide Details")
        let hide = try #require(menu.toggleDetails)
        fixture.focused = false
        #expect(menu.toggleDetails == nil)
        hide()
        fixture.focused = true
        let other = fixture.menu
        model.presentation.menuState = other.state
        #expect(menu.toggleDetails == nil)
        hide()
        #expect(other.toggleDetails != nil)
        model.presentation.menuState = menu.state
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(menu.state.marker)
        let attached = try #require(menu.toggleDetails)
        menu.state.marker.removeFromSuperview()
        attached()
        #expect(menu.visibleDetail?.id == "one")
        let defaults = try #require(UserDefaults(suiteName: fixture.suite))
        let writes = fixture.harness.engine.localChangeCount()
        let previousSelection = menu.itemSelection(for: model.filteredItems(in: fixture.store))
        let previous = try #require(menu.target(id: "one"))
        menu.toggleDetails?()
        #expect(menu.detailsTitle == "Show Details")
        #expect(menu.visibleDetail?.id == nil)
        #expect(!menu.canUse(previous))
        previousSelection.wrappedValue = ["two"]
        #expect(model.selectedItemId == "one")
        #expect(!menu.canNavigate(.back))
        #expect(VaultSplitViewModel(userDefaults: defaults).presentation.showsDetails)
        let show = try #require(menu.toggleDetails)
        menu.itemSelection(for: model.filteredItems(in: fixture.store)).wrappedValue = ["two"]
        show()
        #expect(!model.presentation.showsDetails)
        menu.toggleDetails?()
        hide()
        #expect(menu.visibleDetail?.id == "two")
        #expect(!menu.canNavigate(.back))
        #expect(fixture.harness.engine.localChangeCount() == writes)
        menu.toggleDetails?()
        let dismissed = try #require(menu.toggleDetails)
        model.mainWindowClosed()
        dismissed()
        #expect(model.presentation.showsDetails)
        #expect(menu.toggleDetails == nil)
    }

    @Test
    func leavingDetailsExpiresRevealsFieldActionsAndPreviousApprovals() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.bindNavigation(to: store)
        model.selectedItemId = "protected"
        try await fixture.verifySelected()
        let stale = try #require(menu.toggleDetails)
        fixture.harness.engine.storedItems[2].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        stale()
        #expect(menu.visibleDetail?.id == "protected")
        let selected = try #require(menu.target(id: "protected"))
        try #require(selected.authorized)
        let access = try #require(VaultDetailAccess(store: store, model: model, id: selected.id))
        let copy = try #require(menu.fieldCopy(.password, access: access))
        let present = try #require(access.largeTypeAction("password"))
        menu.perform(.reveal, on: selected)
        try #require(access.primaryVisible)
        let item = try #require(model.selectedItem(in: store))
        let trash = try #require(model.requestTrash(item, from: .detail, store: store))
        #expect(menu.toggleDetails == nil)
        #expect(model.trashTarget == trash)
        model.cancelTrash()
        menu.toggleDetails?()
        #expect(model.confirmTrash(trash, store: store) == nil)
        #expect(!access.isCurrent)
        #expect(model.presentation.primary == nil)
        #expect(menu.target(id: selected.id)?.authorized == false)
        menu.toggleDetails?()
        #expect(menu.visibleDetail?.id == selected.id)
        #expect(menu.target(id: selected.id)?.authorized == false)
        try await fixture.verifySelected()
        access.togglePrimary()
        copy.perform()
        present()
        menu.perform(.reveal, on: selected)
        #expect(model.presentation.primary == nil)
        #expect(model.largeTypePage(store: store) == nil)
        #expect(!menu.canUse(selected))
        #expect(fixture.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func hidingDetailsDropsTheSshKeyAndStopsFurtherFieldRequests() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let key = TestFixtures.sshKey(id: "ssh", name: "Key")
        let engine = fixture.harness.engine
        engine.storedItems.append(key)
        engine.storedSshPrivateKeys = [key.id: UUID().uuidString]
        let store = fixture.store
        try store.reloadItemsFromSharedStorage()
        let model = fixture.model
        let menu = fixture.menu
        model.bindNavigation(to: store)
        model.selectedItemId = key.id
        let revealed = await model.revealSshPrivateKey(of: key, store: store)
        try #require(revealed)
        menu.toggleDetails?()
        let copied = await model.copySshPrivateKey(of: key, store: store)
        let presented = await model.revealSshPrivateKey(of: key, store: store)
        #expect(!copied && !presented)
        #expect(engine.sshPrivateKeyCallCount == 1)
        menu.toggleDetails?()
        let cleared = model.revealedSshPrivateKey(of: key, store: store) == nil
        #expect(cleared)
        #expect(fixture.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func hiddenDetailsKeepListCommandsAndCannotInterruptADraftOrConfirmation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu
        let store = fixture.store
        model.bindNavigation(to: store)
        model.selectedItemId = "one"
        menu.toggleDetails?()
        let show = try #require(menu.toggleDetails)
        let row = try #require(menu.rowTarget(for: ["one"]))
        #expect(menu.canCopy(.password, on: row))
        #expect(!row.permits(.reveal))
        #expect(row.permits(.largeType))
        menu.perform(.reveal, on: row)
        let hidden = try #require(VaultDetailAccess(store: store, model: model, id: row.id))
        hidden.togglePrimary()
        #expect(model.presentation.primary == nil)
        #expect(menu.fieldCopy(.password, access: hidden) == nil)
        #expect(hidden.largeTypeAction("password") == nil)
        menu.perform(.largeType, on: row)
        #expect(model.largeTypePage(store: store) != nil)
        #expect(menu.toggleDetails == nil)
        model.dismissLargeType()
        menu.perform(.edit, on: row)
        let mode = try #require(model.presentedEditorMode)
        let editor = ItemEditorSession(store: store, model: model, mode: mode)
        editor.draft.name = "Edited"
        editor.requestDismissal()
        let request = try #require(editor.confirmation)
        #expect(menu.toggleDetails == nil)
        show()
        #expect(editor.confirmation == request)
        #expect(editor.hasChanges)
        #expect(editor.draftState == .current)
        editor.discard(request)
        show()
        #expect(!model.presentation.showsDetails)
        model.isGeneratorPresented = true
        #expect(menu.toggleDetails == nil)
        model.isGeneratorPresented = false
        menu.newFolder()
        let form = try #require(menu.folderForm)
        #expect(menu.toggleDetails == nil)
        menu.cancel(form)
        let fresh = try #require(menu.target(id: row.id))
        menu.perform(.trash, on: fresh)
        let prompt = try #require(menu.state.pending)
        #expect(menu.toggleDetails == nil)
        #expect(menu.state.pending == prompt)
        let queued = try #require(menu.confirm(prompt))
        menu.toggleDetails?()
        await queued.value
        #expect(menu.visibleDetail?.id == row.id)
        #expect(!hidden.isCurrent)
        #expect(!menu.canUse(row))
        #expect(store.publishedItem(for: row.id)?.deletedDate == nil)
    }

    @Test
    func hidingRetiresDetailHandoffsAndOnlyAnExplicitOpenRestoresThePane() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.bindNavigation(to: store)
        model.selectedItemId = "protected"
        let detail = try #require(model.detailTarget(for: "protected", store: store))
        let pending = VaultPresentationState.Handoff(destination: .detail(.reveal, detail, requiresVerification: true))
        model.presentation.handoff = pending
        menu.toggleDetails?()
        #expect(model.presentation.handoff == nil)
        #expect(menu.visibleDetail?.id == nil)
        let source = VaultWindowTarget(store: store, model: model, version: detail.version)
        let open = VaultPresentationState.Handoff(destination: .window(.openInMainWindow, source))
        model.presentation.handoff = open
        #expect(menu.toggleDetails == nil)
        menu.finishHandoff(open)
        #expect(menu.visibleDetail?.id == "protected")
        #expect(!menu.canNavigate(.back))
        try await fixture.verifySelected()
        menu.finishHandoff(pending, verified: true)
        #expect(model.presentation.primary == nil)
        menu.toggleDetails?()
        menu.go(to: .watchtower)
        let jump = menu.watchtowerAction(for: "two")
        jump()
        #expect(menu.visibleDetail?.id == "two")
        menu.navigate(.back)
        #expect(model.selectedSection == .watchtower)
        menu.toggleDetails?()
        jump()
        #expect(model.selectedSection == .watchtower)
        menu.navigate(.back)
        #expect(model.selectedItemId == "protected")
        #expect(!menu.canNavigate(.back))
        menu.toggleDetails?()
        #expect(menu.target(id: "protected")?.authorized == false)
        menu.navigate(.forward)
        #expect(model.selectedSection == .watchtower)
        menu.navigate(.forward)
        #expect(menu.visibleDetail?.id == "two")
    }

    @Test
    func verificationLockAndAccountChangesRejectDelayedVisibilityCommands() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.bindNavigation(to: store)
        model.selectedItemId = "protected"
        let hide = try #require(menu.toggleDetails)
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.repromptGate = gate
        let verification = Task { try await fixture.verifySelected() }
        try await gate.waitUntilEntered()
        #expect(menu.toggleDetails == nil)
        hide()
        #expect(model.presentation.showsDetails)
        gate.open()
        try await verification.value
        let approved = try #require(menu.toggleDetails)
        try await store.lock()
        #expect(menu.toggleDetails == nil)
        try await fixture.unlock()
        model.bindNavigation(to: store)
        model.selectedItemId = "protected"
        approved()
        #expect(menu.toggleDetails == nil)
        let second = fixture.menu
        #expect(second.visibleDetail?.id == "protected")
        #expect(second.target(id: "protected")?.authorized == false)
        let prior = try #require(second.toggleDetails)
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "another@example.invalid",
            masterPassword: fixture.harness.engine.expectedMasterPassword
        )
        model.bindNavigation(to: store)
        model.selectedItemId = "protected"
        prior()
        #expect(second.toggleDetails == nil)
        #expect(fixture.menu.visibleDetail?.id == "protected")
        #expect(fixture.menu.target(id: "protected")?.authorized == false)
    }

    @Test
    func viewTogglesRestoreOnlyIndependentDisplayPreferences() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let defaults = try #require(UserDefaults(suiteName: fixture.suite))
        let menu = fixture.menu
        let model = fixture.model
        let counts = menu.showCountsBinding
        let compact = menu.compactListBinding
        #expect(counts.wrappedValue)
        #expect(!compact.wrappedValue)
        #expect(model.hidesEmptyCategories)
        model.selectedItemId = "one"
        counts.wrappedValue = false
        let countsOnly = VaultSplitViewModel(userDefaults: defaults)
        #expect(!countsOnly.showsSidebarCounts)
        #expect(!countsOnly.usesCompactList)
        compact.wrappedValue = true
        let both = VaultSplitViewModel(userDefaults: defaults)
        #expect(!both.showsSidebarCounts)
        #expect(both.usesCompactList)
        #expect(both.hidesEmptyCategories)
        let stored = defaults.persistentDomain(forName: fixture.suite) ?? [:]
        let displayOnly = stored.count == 2 && stored.values.allSatisfy { $0 is Bool }
        #expect(displayOnly)
        counts.wrappedValue = true
        menu.hideEmpty(false)
        let compactOnly = VaultSplitViewModel(userDefaults: defaults)
        #expect(compactOnly.showsSidebarCounts)
        #expect(compactOnly.usesCompactList)
        #expect(!compactOnly.hidesEmptyCategories)
        compact.wrappedValue = false
        #expect(!VaultSplitViewModel(userDefaults: defaults).usesCompactList)
        #expect(!model.hidesEmptyCategories)
    }

    @Test
    func groupingPersistsOnlyItsOwnChoiceAndKeepsTheCurrentAuthority() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        let defaults = try #require(UserDefaults(suiteName: fixture.suite))
        let grouping = menu.groupByTypeBinding
        let writes = fixture.harness.engine.localChangeCount()
        #expect(!grouping.wrappedValue)
        model.selectedItemId = "protected"
        let locked = try #require(menu.rowTarget(for: ["protected"]))
        let original = menu.itemSelection(for: model.filteredItems(in: fixture.store))
        grouping.wrappedValue = true
        let persisted = defaults.persistentDomain(forName: fixture.suite) ?? [:]
        let onlyChoice = persisted.count == 1 && persisted[VaultSplitViewModel.groupsByTypeKey] as? Bool == true
        #expect(onlyChoice)
        let reopened = VaultSplitViewModel(userDefaults: defaults)
        #expect(reopened.groupsByType)
        #expect(!reopened.usesCompactList)
        #expect(reopened.showsSidebarCounts)
        #expect(reopened.hidesEmptyCategories)
        #expect(menu.canUse(locked))
        #expect(!locked.authorized)
        try await fixture.verifySelected()
        let approved = try #require(menu.rowTarget(for: ["protected"]))
        menu.compactListBinding.wrappedValue = true
        menu.showCountsBinding.wrappedValue = false
        grouping.wrappedValue = false
        original.wrappedValue = ["two"]
        #expect(model.selectedItemId == "protected")
        #expect(approved.authorized)
        #expect(menu.canUse(approved))
        #expect(!menu.canUse(locked))
        let restored = VaultSplitViewModel(userDefaults: defaults)
        #expect(!restored.groupsByType)
        #expect(restored.usesCompactList)
        #expect(!restored.showsSidebarCounts)
        #expect(fixture.harness.engine.localChangeCount() == writes)
    }

    @Test
    func groupsPartitionOnlyTheFilteredItemsInTheirExistingOrder() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        let menu = fixture.menu
        var gated = TestFixtures.secureNote(id: "gated", name: "Private", notes: "Concealed")
        gated.reprompt = 1
        var future = TestFixtures.secureNote(id: "future", name: "Bank", notes: nil)
        future.cipherType = .other(code: 12)
        future.secureNote = nil
        var another = future
        another.id = "another"
        another.cipherType = .other(code: 13)
        fixture.harness.engine.storedItems = [
            TestFixtures.sshKey(id: "key", name: "Key"),
            TestFixtures.login(id: "long", name: "Zebra bank", folderId: "work"),
            TestFixtures.login(id: "short", name: "Bank"),
            TestFixtures.card(id: "card", name: "Bank", folderId: "work"),
            TestFixtures.identity(id: "contact", name: "Contact"),
            TestFixtures.login(
                id: "api", name: "Bank",
                fields: [FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil)],
                isApiCredential: true
            ),
            TestFixtures.secureNote(id: "env", name: "Config", notes: "MODE=test"),
            TestFixtures.sshKey(id: "deleted", name: "Old", deletedDate: "2026-12-01T00:00:00Z"),
            another, gated, future,
        ]
        try store.reloadItemsFromSharedStorage()
        let before = fixture.harness.engine.localChangeCount()
        menu.sort(by: .name)
        menu.sort(ascending: false)
        let original = model.filteredItems(in: store).map(\.id)
        menu.groupByTypeBinding.wrappedValue = true
        var groups: [VaultItemGroup] {
            VaultItemGroup.grouped(model.filteredItems(in: store))
        }
        var ids: [[String]] {
            groups.map { $0.items.map(\.id) }
        }
        let expected = ["Logins", "API Credentials", "Cards", "Identities", "Secure Notes", "SSH Keys", "Other"]
        #expect(groups.map(\.title) == expected)
        #expect(ids == [
            ["long", "short"], ["api"], ["card"], ["contact"], ["gated", "env"], ["key"], ["another", "future"],
        ])
        #expect(store.publishedNoteSubtitle(for: gated.id) == nil)
        #expect(menu.target(id: gated.id)?.authorized == false)
        menu.searchBinding.wrappedValue = "bank"
        #expect(ids.first == ["short", "long"])
        #expect(ids.dropFirst().first == ["api"])
        menu.searchBinding.wrappedValue = "not-a-result"
        #expect(ids.isEmpty)
        menu.searchBinding.wrappedValue = ""
        menu.groupByTypeBinding.wrappedValue = false
        #expect(model.filteredItems(in: store).map(\.id) == original)
        menu.groupByTypeBinding.wrappedValue = true
        menu.go(to: .folder(id: "work"))
        #expect(ids == [["long"], ["card"]])
        menu.go(to: .environments)
        #expect(groups.map(\.title) == ["Secure Notes"])
        #expect(ids == [["env"]])
        menu.go(to: .trash)
        #expect(ids == [["deleted"]])
        menu.go(to: .watchtower)
        let audit = model.navigation.viewport
        menu.groupByTypeBinding.wrappedValue = false
        #expect(model.selectedSection == .watchtower)
        #expect(model.navigation.viewport === audit)
        #expect(fixture.harness.engine.localChangeCount() == before)
    }

    @Test
    func regroupingDoesNotReviveABatchAfterRefresh() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let store = fixture.store
        let model = fixture.model
        let engine = fixture.harness.engine
        engine.storedItems.append(TestFixtures.card(id: "card", name: "Card"))
        try store.reloadItemsFromSharedStorage()
        menu.itemSelection(for: model.filteredItems(in: store)).wrappedValue = ["one", "card"]
        let batch = try #require(menu.batchTarget())
        menu.groupByTypeBinding.wrappedValue = true
        #expect(menu.canApplyBatch(.trash, to: batch))
        let original = engine.storedItems
        engine.storedItems.removeLast()
        try store.reloadItemsFromSharedStorage()
        engine.storedItems = original
        try store.reloadItemsFromSharedStorage()
        menu.groupByTypeBinding.wrappedValue = false
        #expect(menu.selectionNeedsRepair)
        #expect(menu.batchTarget() == nil)
        #expect(!menu.canApplyBatch(.trash, to: batch))
    }

    @Test
    func viewBindingsExpireWhenTheSameWindowRegainsFocus() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        model.presentation.menuState = menu.state
        let items = model.filteredItems(in: fixture.store)
        let id = try #require(items.first?.id)

        func changeView(after transition: () -> Void) {
            let selection = menu.itemSelection(for: items)
            let counts = menu.showCountsBinding
            let compact = menu.compactListBinding
            let grouping = menu.groupByTypeBinding
            transition()
            selection.wrappedValue = [id]
            counts.wrappedValue = false
            compact.wrappedValue = true
            grouping.wrappedValue = true
        }

        changeView {
            fixture.focused = false
            menu.mainWindowResigned()
            fixture.focused = true
        }
        #expect(menu.navigationAvailable)
        #expect(model.listSelection.ids.isEmpty)
        #expect(model.showsSidebarCounts)
        #expect(!model.usesCompactList)
        #expect(!model.groupsByType)

        changeView {
            menu.state.focusRevision &+= 1
        }
        let selected = model.selectedItemId == id
        #expect(selected)
        #expect(!model.showsSidebarCounts)
        #expect(model.usesCompactList)
        #expect(model.groupsByType)
    }

    @Test
    func retainedViewBindingsRecheckWindowSheetsAndSessionBeforeWriting() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        let counts = menu.showCountsBinding
        let compact = menu.compactListBinding
        let grouping = menu.groupByTypeBinding
        let selection = menu.itemSelection(for: model.filteredItems(in: fixture.store))
        func expectDisabled() {
            #expect(!menu.navigationAvailable)
            counts.wrappedValue = false
            compact.wrappedValue = true
            grouping.wrappedValue = true
            #expect(!model.groupsByType)
            #expect(model.showsSidebarCounts)
            #expect(!model.usesCompactList)
        }

        fixture.focused = false
        expectDisabled()
        selection.wrappedValue = ["one"]
        #expect(model.selectedItemId == nil)
        fixture.focused = true
        let other = fixture.menu
        model.presentation.menuState = other.state
        withExtendedLifetime(other) { expectDisabled() }
        model.presentation.menuState = menu.state
        menu.create()
        expectDisabled()
        model.presentedEditorMode = nil
        menu.newFolder()
        let form = try #require(menu.folderForm)
        expectDisabled()
        menu.cancel(form)
        menu.openGenerator()
        expectDisabled()
        model.isGeneratorPresented = false
        menu.requestSignOut()
        let prompt = try #require(menu.state.pending)
        expectDisabled()
        menu.cancel(prompt)
        try await fixture.store.lock()
        expectDisabled()
        try await fixture.unlock()
        expectDisabled()
        let current = VaultMenuContext(store: fixture.store, model: model, state: menu.state) { true }
        current.showCountsBinding.wrappedValue = false
        current.compactListBinding.wrappedValue = true
        #expect(!model.showsSidebarCounts)
        #expect(model.usesCompactList)
    }

    @Test
    func optionalCountsLeaveEmptyCategoriesAndFolderConfirmationIntact() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        let menu = fixture.menu
        fixture.harness.engine.storedItems[0].folderId = "work"
        fixture.harness.engine.storedItems[3].folderId = "work"
        try store.reloadItemsFromSharedStorage()
        let folder = VaultSidebarSection.folder(id: "work")
        menu.hideEmpty(false)
        menu.go(to: .cards)
        menu.hideEmpty(true)
        #expect(model.filteredItems(in: store).isEmpty)
        #expect(model.sidebarCount(for: .cards, in: store) == nil)
        #expect(model.sidebarCount(for: .logins, in: store) == 3)
        #expect(model.sidebarCount(for: folder, in: store) == 1)
        #expect(model.sidebarCount(for: .trash, in: store) == 1)
        menu.showCountsBinding.wrappedValue = false
        menu.compactListBinding.wrappedValue = true
        #expect(model.selectedSection == .cards)
        #expect(!model.isSidebarSectionVisible(.sshKeys, in: store))
        for section in [VaultSidebarSection.cards, .allItems, .logins, .watchtower, folder, .trash] {
            #expect(model.isSidebarSectionVisible(section, in: store))
            #expect(model.sidebarCount(for: section, in: store) == nil)
        }
        menu.go(to: folder)
        #expect(!model.isSidebarSectionVisible(.cards, in: store))
        #expect(model.filteredItems(in: store).count == 1)
        #expect(model.count(for: folder, in: store) == 1)
        let target = try #require(menu.selectedFolder)
        menu.requestFolderDeletion(target)
        let prompt = try #require(menu.state.pending)
        let exact = prompt.message == "2 items will be kept, including any in Trash. Only the folder will be removed."
        #expect(exact)
        menu.cancel(prompt)
        menu.go(to: .trash)
        #expect(model.filteredItems(in: store).count == 1)
        #expect(menu.target(id: "discarded")?.permits(.delete) == true)
    }

    @Test
    func appearancePreservesFilteredSelectionsTargetsHistoryAndAuthorization() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        let menu = fixture.menu
        menu.searchBinding.wrappedValue = "Protected"
        model.selectedItemId = "protected"
        let gated = try #require(menu.target(id: "protected"))
        menu.compactListBinding.wrappedValue = true
        menu.showCountsBinding.wrappedValue = false
        let filtered = model.searchQuery == "Protected" && model.filteredItems(in: store).count == 1
        #expect(filtered)
        #expect(menu.canUse(gated))
        #expect(!gated.authorized)
        try await fixture.verifySelected()
        let approved = try #require(menu.target(id: "protected"))
        menu.compactListBinding.wrappedValue = false
        #expect(menu.canUse(approved))
        #expect(approved.authorized)
        menu.searchBinding.wrappedValue = ""
        let displayed = model.filteredItems(in: store)
        let selection = menu.itemSelection(for: displayed)
        selection.wrappedValue = ["one", "two"]
        menu.go(to: .trash)
        menu.navigate(.back)
        let batch = try #require(menu.batchTarget())
        let clicked = try #require(menu.batchTarget(for: ["protected"]))
        let viewport = model.navigation.viewport
        menu.compactListBinding.wrappedValue = true
        menu.showCountsBinding.wrappedValue = true
        let sameOrder = model.filteredItems(in: store).map(\.id) == displayed.map(\.id)
        #expect(sameOrder)
        #expect(model.navigation.viewport === viewport)
        #expect(menu.canNavigate(.forward))
        #expect(model.listSelection.ids == ["one", "two"])
        #expect(menu.canApplyBatch(.trash, to: clicked))
        #expect(clicked.count == 1)
        #expect(menu.canApplyBatch(.trash, to: batch))
        #expect(batch.count == 2)
        menu.showCountsBinding.wrappedValue = false
        menu.requestSelectionTrash(batch)
        let prompt = try #require(menu.state.pending)
        let exact = menu.title(for: prompt) == "Move 2 items to Trash?"
        #expect(exact)
        menu.cancel(prompt)
        menu.navigate(.forward)
        #expect(model.selectedSection == .trash)
    }

    @Test
    func websiteIconToggleSharesTheSettingsPreferenceAndChangesRowTargets() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let toggle = fixture.menu.showWebsiteIconsBinding
        let item = try #require(store.publishedItem(for: "one"))
        let original = try #require(store.websiteIconTarget(for: item))
        #expect(toggle.wrappedValue)
        toggle.wrappedValue = false
        #expect(!store.showWebsiteIcons)
        #expect(store.websiteIconTarget(for: item) == nil)
        store.showWebsiteIcons = true
        #expect(toggle.wrappedValue)
        store.showWebsiteIcons = false
        #expect(!toggle.wrappedValue)
        toggle.wrappedValue = true
        let replacement = try #require(store.websiteIconTarget(for: item))
        #expect(replacement != original)
    }

    @Test
    func websiteIconToggleRejectsFocusLossSheetsAndExpiredSessions() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let toggle = fixture.menu.showWebsiteIconsBinding
        toggle.wrappedValue = false
        fixture.focused = false
        toggle.wrappedValue = true
        #expect(!store.showWebsiteIcons)
        fixture.focused = true
        fixture.model.isNewFolderSheetPresented = true
        toggle.wrappedValue = true
        #expect(!store.showWebsiteIcons)
        fixture.model.isNewFolderSheetPresented = false
        try await store.lock()
        toggle.wrappedValue = true
        #expect(!store.showWebsiteIcons)
        try await fixture.unlock()
        toggle.wrappedValue = true
        #expect(!store.showWebsiteIcons)
        fixture.menu.showWebsiteIconsBinding.wrappedValue = true
        #expect(store.showWebsiteIcons)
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
        #expect(!menu.canUse(before))
        #expect(menu.canUse(after))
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
        let hasFavorite = fixture.harness.engine.storedItems.contains(where: \.favorite)
        #expect(!hasFavorite)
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
    func queuedMetadataWritesCannotOverwriteNewContent() async throws {
        for action in [VaultItemCommand.favorite, .move("work")] {
            let fixture = try await Fixture()
            defer { fixture.cleanup() }
            let menu = fixture.menu
            let target = try #require(menu.target(id: "one"))
            let task = try #require(menu.perform(action, on: target))
            fixture.harness.engine.storedItems[0].name = "Updated"
            try fixture.store.reloadItemsFromSharedStorage()
            await task.value
            #expect(menu.isAvailable)
            #expect(!menu.canUse(target))
            let current = try #require(fixture.store.publishedItem(for: "one"))
            #expect(current.name == "Updated")
            #expect(!current.favorite)
            #expect(current.folderId == nil)
        }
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
    func cancellingBeforeTheSheetDetachesRefreshesTheSameItemCommandsOnFocusReturn() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let gate = TrashMoveGate()
        gate.open()
        fixture.harness.engine.trashMoveGate = gate
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        menu.refreshCommandFocus()
        let commands = try #require(menu.focusedCommands)
        let target = try #require(commands.target(id: fixture.model.selectedItemId))
        commands.perform(.trash, on: target)
        let canceled = try #require(menu.state.pending)
        #expect(menu.focusedCommands == nil)
        fixture.focused = false
        menu.refreshCommandFocus()
        menu.cancel(canceled)

        let changed = ChangeFlag()
        let enabled = withObservationTracking {
            commands.canUse(target)
        } onChange: {
            changed.fire()
        }
        #expect(!enabled)
        #expect(menu.focusedCommands == nil)
        menu.refreshCommandFocus()
        #expect(!changed.isSet)
        fixture.focused = true
        let regained = menu.refreshCommandFocus()
        #expect(regained)
        #expect(changed.isSet)
        #expect(commands.canUse(target))
        #expect(menu.confirm(canceled) == nil)
        #expect(menu.resumeConfirmation() == nil)
        #expect(gate.enteredCount == 0)

        let returned = try #require(menu.focusedCommands)
        returned.perform(.trash, on: target)
        let confirmed = try #require(menu.state.pending)
        #expect(confirmed != canceled)
        fixture.focused = false
        menu.refreshCommandFocus()
        #expect(menu.confirm(confirmed) == nil)
        #expect(menu.resumeConfirmation() == nil)
        fixture.focused = true
        let restored = menu.refreshCommandFocus()
        #expect(restored)
        let task = try #require(menu.resumeConfirmation())
        #expect(!menu.refreshCommandFocus())
        #expect(menu.resumeConfirmation() == nil)
        await task.value
        #expect(gate.enteredCount == 1)
        #expect(fixture.store.deletedItems.contains { $0.id == "one" })
    }

    @Test
    func publishedMenuFocusCannotOverrideLiveFocusOrRestoreStaleConsent() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        fixture.model.selectedItemId = "one"
        menu.refreshCommandFocus()
        let commands = try #require(menu.focusedCommands)
        let target = try #require(commands.target(id: "one"))
        fixture.focused = false
        #expect(!commands.canUse(target))
        #expect(!commands.canLock)
        commands.perform(.trash, on: target)
        #expect(menu.state.pending == nil)
        fixture.focused = true
        commands.perform(.trash, on: target)
        let prompt = try #require(menu.state.pending)
        fixture.focused = false
        menu.refreshCommandFocus()
        #expect(menu.confirm(prompt) == nil)
        fixture.model.selectedItemId = "two"
        fixture.model.selectedItemId = "one"
        fixture.focused = true
        menu.refreshCommandFocus()
        #expect(menu.resumeConfirmation() == nil)
        #expect(menu.state.pending == nil)
        #expect(!commands.canUse(target))
        #expect(fixture.store.items.contains { $0.id == "one" })
        fixture.model.isNewFolderSheetPresented = true
        #expect(menu.focusedCommands == nil)
        fixture.model.isNewFolderSheetPresented = false
        #expect(menu.focusedCommands != nil)
        try await fixture.store.lock()
        try await fixture.unlock()
        menu.refreshCommandFocus()
        #expect(menu.focusedCommands == nil)
        #expect(!commands.canLock)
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
    func unrelatedReorderingKeepsTheTargetButMetadataChangesRetireOnlyTheOldActions() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = "protected"
        try await fixture.verifySelected()
        let original = try #require(menu.target(id: "protected"))
        let approval = try #require(store.repromptVersion(for: original.id))
        menu.perform(.largeType, on: original)
        menu.perform(.trash, on: original)
        let request = try #require(menu.state.pending)

        fixture.harness.engine.storedItems[1].name = "Unrelated"
        fixture.harness.engine.storedItems.swapAt(0, 2)
        try store.reloadItemsFromSharedStorage()
        #expect(menu.target(id: original.id) == original)
        #expect(menu.state.pending == request)
        #expect(menu.title(for: request) != nil)
        #expect(model.presentedLargeType(store: store) != nil)

        fixture.harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(store.repromptVersion(for: original.id) == approval)
        #expect(menu.state.pending == nil)
        #expect(menu.confirm(request) == nil)
        #expect(model.presentedLargeType(store: store) == nil)
        let starred = try #require(menu.target(id: original.id))
        #expect(starred.permits(.edit))
        await menu.perform(.move("work"), on: original)?.value
        #expect(store.publishedItem(for: original.id)?.folderId == nil)
        await menu.perform(.move("work"), on: starred)?.value
        #expect(store.publishedItem(for: original.id)?.folderId == "work")
        #expect(store.repromptVersion(for: original.id) == approval)
        menu.perform(.edit, on: starred)
        #expect(model.presentedEditorMode == nil)

        fixture.harness.engine.storedItems[0].favorite.toggle()
        fixture.harness.engine.storedItems[0].folderId = nil
        try store.reloadItemsFromSharedStorage()
        #expect(store.repromptVersion(for: original.id) == approval)
        var launches = 0
        menu.perform(.website, on: original) { _ in launches += 1 }
        #expect(launches == 0)
        let current = try #require(menu.target(id: original.id))
        menu.perform(.website, on: current) { _ in launches += 1 }
        #expect(launches == 1)
    }

    @Test
    func aSecondContentChangeAfterFreshApprovalCannotRestoreEarlierCommands() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let menu = fixture.menu
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = "protected"
        try await fixture.verifySelected()
        let first = try #require(menu.target(id: "protected"))
        let original = fixture.harness.engine.storedItems[2]
        fixture.harness.engine.storedItems[2].login?.password = UUID().uuidString
        try store.reloadItemsFromSharedStorage()
        try await fixture.verifySelected()
        let second = try #require(menu.target(id: first.id))
        #expect(second.permits(.largeType))
        menu.perform(.largeType, on: first)
        #expect(model.presentedLargeType(store: store) == nil)
        menu.perform(.largeType, on: second)
        #expect(model.presentedLargeType(store: store) != nil)

        fixture.harness.engine.storedItems[0].name = "Other"
        try store.reloadItemsFromSharedStorage()
        #expect(menu.target(id: first.id) == second)
        #expect(model.presentedLargeType(store: store) != nil)
        fixture.harness.engine.storedItems[2] = original
        try store.reloadItemsFromSharedStorage()
        #expect(model.presentedLargeType(store: store) == nil)
        #expect(menu.target(id: first.id)?.permits(.edit) == false)
        try await fixture.verifySelected()
        for retired in [first, second] {
            menu.perform(.edit, on: retired)
            menu.perform(.largeType, on: retired)
            menu.perform(.trash, on: retired)
            #expect(model.presentedEditorMode == nil)
            #expect(model.presentedLargeType(store: store) == nil)
            #expect(menu.state.pending == nil)
        }
        let latest = try #require(menu.target(id: first.id))
        menu.perform(.edit, on: latest)
        let editor = try #require(model.presentedEditorMode)
        #expect(editor.access?.target.version == store.itemVersion(for: first.id))
        #expect(editor.draft.state(for: editor.access, in: store) == .current)
    }

    @Test
    func editingTheClickedRowUsesItsSelectionAndExpiresWithTheSession() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.selectedItemId = "one"
        let clicked = try #require(menu.target(id: "two"))
        menu.perform(.edit, on: clicked)
        let editor = try #require(model.presentedEditorMode)
        #expect(model.selectedItemId == "two")
        #expect(editor.access?.target.version == store.itemVersion(for: "two"))
        #expect(editor.draft.state(for: editor.access, in: store) == .current)
        model.openItemFromQuickAccess(id: "one", in: store)
        model.openItemFromQuickAccess(id: "two", in: store)
        #expect(editor.draft.state(for: editor.access, in: store) == .unavailable)
        model.presentedEditorMode = nil
        #expect(editor.draft.state(for: editor.access, in: store) == .expired)
        menu.perform(.edit, on: clicked)
        #expect(model.presentedEditorMode == nil)

        menu.create(.secureNote)
        let unsaved = try #require(model.presentedEditorMode)
        try await store.lock()
        try await fixture.unlock()
        #expect(unsaved.draft.state(for: unsaved.access, in: store) == .expired)
    }

    @Test
    func returningToTheSameVersionAfterQuickAccessStillRequiresFreshActions() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu
        model.selectedItemId = "protected"
        try await fixture.verifySelected()
        let old = try #require(menu.target(id: "protected"))
        menu.perform(.trash, on: old)
        let request = try #require(menu.state.pending)
        fixture.focused = false
        #expect(menu.confirm(request) == nil)
        model.openItemFromQuickAccess(id: "two", in: fixture.store)
        model.openItemFromQuickAccess(id: "protected", in: fixture.store)
        try await fixture.verifySelected()
        fixture.focused = true
        #expect(menu.resumeConfirmation() == nil)
        #expect(menu.state.pending == nil)
        let current = try #require(menu.target(id: "protected"))
        #expect(old.version == current.version)
        #expect(!menu.canUse(old))
        #expect(menu.canUse(current))
        menu.perform(.largeType, on: old)
        #expect(model.presentedLargeType(store: fixture.store) == nil)
        menu.perform(.largeType, on: current)
        #expect(model.presentedLargeType(store: fixture.store) != nil)
    }

    @Test
    func aNewRequestRetiresEvenAnAlreadyQueuedConfirmation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let gate = TrashMoveGate()
        gate.open()
        fixture.harness.engine.trashMoveGate = gate
        let menu = fixture.menu
        let target = try #require(menu.target(id: "one"))
        menu.perform(.trash, on: target)
        let first = try #require(menu.state.pending)
        let removal = try #require(menu.confirm(first))
        menu.requestSignOut()
        let second = try #require(menu.state.pending)
        let signOut = try #require(menu.confirm(second))
        menu.perform(.trash, on: target)
        let latest = try #require(menu.state.pending)
        menu.cancel(latest)
        await removal.value
        await signOut.value
        #expect(gate.enteredCount == 0)
        #expect(fixture.store.status == .unlocked)
        #expect(menu.canUse(target))
    }

    @Test
    func anAlreadyQueuedRemovalCannotOutliveAnIdenticalRecreation() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let gate = TrashMoveGate()
        gate.open()
        fixture.harness.engine.trashMoveGate = gate
        let menu = fixture.menu
        let target = try #require(menu.target(id: "one"))
        menu.perform(.trash, on: target)
        let pending = try #require(menu.state.pending)
        let task = try #require(menu.confirm(pending))
        let item = fixture.harness.engine.storedItems.removeFirst()
        try fixture.store.reloadItemsFromSharedStorage()
        fixture.harness.engine.storedItems.insert(item, at: 0)
        try fixture.store.reloadItemsFromSharedStorage()
        await task.value
        #expect(gate.enteredCount == 0)
        #expect(fixture.store.items.contains { $0.id == "one" })
        #expect(menu.target(id: "one") != target)
    }

    @Test
    func permanentDeletionRequiresASettledTrashPublication() async throws {
        let fixture = try await Fixture()
        defer { fixture.cleanup() }
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.trashMoveGate = gate
        let menu = fixture.menu
        fixture.model.selectedSection = .trash
        let before = try #require(menu.target(id: "discarded"))
        menu.perform(.delete, on: before)
        let pending = try #require(menu.state.pending)
        let moving = Task { try await fixture.store.softDeleteItem(id: "discarded") }
        try await gate.waitUntilEntered()
        let held = try #require(menu.target(id: "discarded"))
        #expect(!held.permits(.delete))
        #expect(menu.confirm(pending) == nil)
        menu.perform(.delete, on: held)
        #expect(menu.state.pending == nil)
        gate.open()
        try await moving.value
        let final = try #require(menu.target(id: "discarded"))
        #expect(final.permits(.delete))
        menu.perform(.delete, on: held)
        #expect(menu.state.pending == nil)
        #expect(gate.enteredCount == 1)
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
                TestFixtures.login(id: "two", name: "Second", revisionDate: "2026-12-05T00:00:00Z"),
                gated,
                TestFixtures.login(
                    id: "discarded", name: "Discarded", revisionDate: "2026-12-19T00:00:00Z",
                    deletedDate: "2026-12-20T00:00:00Z"
                ),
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

        func verifySelected() async throws {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = harness.engine.expectedMasterPassword
            let verified = await model.submitRepromptPassword(for: item, store: store)
            try #require(verified)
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
