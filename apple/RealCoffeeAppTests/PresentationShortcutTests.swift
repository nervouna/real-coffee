import AppKit
import Carbon
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct PresentationShortcutTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let quick = QuickAccessViewModel()
        let state = VaultMenuState()
        var store: VaultStore { harness.store }
        var focused = true
        var opens = 0
        lazy var menu = VaultMenuContext(store: store, model: model, state: state) { [weak self] in
            self?.focused == true
        }
        lazy var large = LargeTypeWindowController(store: store, viewModel: model, show: { panel in
            panel.contentView?.layoutSubtreeIfNeeded()
        })
        lazy var controller = QuickAccessPanelController(
            store: store, viewModel: quick, mainModel: model, largeTypeController: large
        )

        init(_ items: [FfiVaultItem]) async throws {
            harness.engine.storedItems = items
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: "fixture@example.invalid",
                masterPassword: harness.engine.expectedMasterPassword
            )
            quick.onOpenMainWindow = { [weak self] in
                self?.opens += 1
            }
        }

        func showQuick(_ id: String) async throws -> QuickAccessViewModel.RowTarget {
            focused = false
            controller.beginPresentation()
            await quick.prepareForPresentation(store: store)
            quick.selectedItemId = id
            return try #require(quick.rowTarget(for: id, store: store))
        }

        func verify(biometric: Bool = false) async throws -> Bool {
            let current = try #require(model.selectedItem(in: store))
            if biometric {
                return await model.submitRepromptBiometrics(for: current, store: store)
            }
            model.repromptPassword = harness.engine.expectedMasterPassword
            return await model.submitRepromptPassword(for: current, store: store)
        }

        func cleanup() {
            controller.dismiss()
            large.panel?.cancelOperation(nil)
            harness.cleanup()
        }
    }

    @MainActor
    private final class MenuTarget: NSObject {
        let menu: VaultMenuContext
        var event: NSEvent?
        var count = 0

        init(menu: VaultMenuContext) {
            self.menu = menu
        }

        @objc func performShortcut(_ sender: NSMenuItem) {
            guard let event, let action = sender.representedObject as? VaultPresentationAction,
                  let target = menu.target(id: menu.model.selectedItemId) else { return }
            count += 1
            menu.perform(action.command, on: target, event: event)
        }
    }

    private func key(
        _ modifiers: NSEvent.ModifierFlags,
        letter: String = "p",
        repeated: Bool = false,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: windowNumber, context: nil, characters: letter,
            charactersIgnoringModifiers: letter, isARepeat: repeated,
            keyCode: UInt16(letter == "l" ? kVK_ANSI_L : kVK_ANSI_P)
        ))
    }

    @Test
    func keyboardEquivalentsAndQuickAccessHintsAgree() {
        #expect(VaultPresentationAction.reveal.keys == "⌘P")
        #expect(VaultPresentationAction.largeType.keys == "⇧⌘P")
        #expect(VaultPresentationAction.reveal.shortcut.key == "p")
        #expect(VaultPresentationAction.reveal.shortcut.modifiers == .command)
        #expect(VaultPresentationAction.largeType.shortcut.key == "p")
        #expect(VaultPresentationAction.largeType.shortcut.modifiers == [.shift, .command])
    }

    @Test
    func nativeMenuKeyEquivalentsToggleExactlyOnce() async throws {
        let item = TestFixtures.login(id: "login", name: "Login", username: nil)
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = item.id
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let menu = NSMenu(title: "Item")
        menu.autoenablesItems = false
        let target = MenuTarget(menu: fixture.menu)
        for action in [VaultPresentationAction.reveal, .largeType] {
            let shortcut = action.shortcut
            let letter = String(shortcut.key.character)
            let item = menu.addItem(
                withTitle: action.title(), action: #selector(MenuTarget.performShortcut(_:)),
                keyEquivalent: shortcut.modifiers.contains(.shift) ? letter.uppercased() : letter
            )
            item.keyEquivalentModifierMask = shortcut.modifiers.contains(.command) ? .command : []
            item.target = target
            item.representedObject = action
            item.isEnabled = true
        }
        let reveal = try key(.command)
        let large = try key([.command, .shift], letter: "P")
        let before = fixture.harness.pasteboard.changeCount
        for (index, event) in [reveal, reveal, large, large].enumerated() {
            target.event = event
            #expect(menu.performKeyEquivalent(with: event))
            #expect(target.count == index + 1)
            #expect(detail.primaryVisible == (index == 0))
            #expect((model.largeTypePage(store: store) != nil) == (index == 2))
        }
        let reserved = try key([.option, .command], letter: "l")
        target.event = reserved
        #expect(!menu.performKeyEquivalent(with: reserved))
        #expect(target.count == 4)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func commandLLocksTheKeyPanelAndTheReservedChordDoesNothing(_ showPanel: Bool) async throws {
        let login = TestFixtures.login(id: "login", name: "Login", username: nil)
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let row = try await fixture.showQuick(login.id)
        if showPanel {
            try #require(fixture.quick.present(.largeType, target: row, store: fixture.store))
            #expect(fixture.model.largeTypePage(store: fixture.store)?.count == 1)
        }
        let panel = fixture.large.panel
        let number = panel?.windowNumber ?? 0
        let reserved = try key([.command, .option], letter: "l", windowNumber: number)
        let lock = try key(.command, letter: "l", windowNumber: number)
        let before = fixture.harness.pasteboard.changeCount
        if showPanel {
            let active = try #require(panel)
            #expect(active.route(reserved) === reserved)
            #expect(fixture.large.panel === active)
            #expect(active.route(lock) == nil)
        } else {
            #expect(fixture.controller.routeKeyDown(reserved, responder: nil) === reserved)
            #expect(fixture.large.panel == nil)
            #expect(fixture.opens == 0)
            #expect(fixture.controller.routeKeyDown(lock, responder: nil) == nil)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while fixture.store.status == .unlocked, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fixture.store.status == .locked)
        #expect(fixture.model.largeTypePage(store: fixture.store) == nil)
        #expect(!fixture.quick.isPresented)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func aPendingQuickCopyOwnsThePromptAndCannotTurnIntoPresentation() async throws {
        var note = TestFixtures.secureNote(id: "note", name: "Note", notes: "A=B", fields: [
            FfiVaultField(name: "Other", fieldType: .hidden, value: UUID().uuidString, linkedId: nil),
        ])
        note.reprompt = 1
        let fixture = try await Fixture([note])
        defer { fixture.cleanup() }
        let row = try await fixture.showQuick(note.id)
        let quick = fixture.quick
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        #expect(quick.presentationActions(for: row, store: store) == [.largeType])
        #expect(!quick.copy(.primary, store: store, target: row))
        let request = try #require(quick.pendingReprompt)
        let generation = quick.repromptGeneration
        let chords: [NSEvent.ModifierFlags] = [.command, [.command, .shift]]
        for flags in chords {
            let event = try key(flags)
            #expect(fixture.controller.routeKeyDown(event, responder: nil) === event)
        }
        #expect(!quick.present(.largeType, target: row, store: store))
        #expect(quick.pendingReprompt == request)
        #expect(quick.repromptGeneration == generation)
        #expect(fixture.opens == 0)
        #expect(fixture.model.largeTypePage(store: store) == nil)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func reopeningWithANewBootstrapEpochCannotCarryACommandOrApproval(_ duringTransition: Bool) async throws {
        var login = TestFixtures.login(id: "login", name: "Login")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = login.id
        let verified = try await fixture.verify()
        try #require(verified)
        let oldMenu = fixture.menu
        let row = try await fixture.showQuick(login.id)
        try #require(fixture.quick.present(.reveal, target: row, store: store))
        let request = try #require(model.presentation.handoff)
        #expect(!request.requiresVerification)
        let before = fixture.harness.pasteboard.changeCount
        let session = store.sessionEpoch
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.sessionTransitionGate = gate
        let transition = Task { try await store.bootstrap() }
        try await gate.waitUntilEntered()
        fixture.focused = true
        #expect(store.sessionEpoch != session)
        if duringTransition {
            oldMenu.finishHandoff(request)
            #expect(model.presentation.handoff == nil)
        }
        gate.open()
        try await transition.value
        let reopened = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        reopened.finishHandoff(request)
        #expect(model.presentation.handoff == nil)
        #expect(model.selectedItemId == login.id)
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        #expect(!detail.canReadFields)
        #expect(!detail.primaryVisible)
        let fresh = try await fixture.verify()
        try #require(fresh)
        oldMenu.finishHandoff(request, verified: true)
        reopened.finishHandoff(request, verified: true)
        #expect(!detail.primaryVisible)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func aQuickMenuCapturedBeforeApprovalCannotBorrowThatApproval() async throws {
        var login = TestFixtures.login(id: "login", name: "Login")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = login.id
        let quick = fixture.quick
        let original = try await fixture.showQuick(login.id)
        let epoch = model.detailRevealEpoch
        let verified = try await fixture.verify()
        try #require(verified)
        #expect(model.detailRevealEpoch == epoch)
        #expect(!quick.present(.largeType, target: original, store: store))
        #expect(!quick.present(.reveal, target: original, store: store))
        #expect(fixture.opens == 0)
        let current = try #require(quick.rowTarget(for: login.id, store: store))
        try #require(quick.present(.largeType, target: current, store: store))
        #expect(model.largeTypePage(store: store) != nil)
    }

    @Test
    func quickMenusCannotSurviveQuerySelectionAuthorityOrSessionChanges() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let other = TestFixtures.card(id: "other", name: "Other")
        var ssh = TestFixtures.sshKey(id: "ssh", name: "SSH")
        ssh.reprompt = 1
        let fixture = try await Fixture([login, other, ssh])
        defer { fixture.cleanup() }
        let quick = fixture.quick
        let store = fixture.store
        let first = try await fixture.showQuick(login.id)
        let before = fixture.harness.pasteboard.changeCount
        quick.updateSearchQuery("Login", in: store)
        quick.updateSearchQuery("", in: store)
        quick.selectedItemId = login.id
        let second = try #require(quick.rowTarget(for: login.id, store: store))
        quick.selectedItemId = other.id
        quick.selectedItemId = login.id
        let third = try #require(quick.rowTarget(for: login.id, store: store))
        fixture.model.endDetailReveal()
        let fourth = try #require(quick.rowTarget(for: login.id, store: store))
        fixture.harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let unsupported = try #require(quick.rowTarget(for: ssh.id, store: store))
        #expect(quick.presentationActions(for: unsupported, store: store).isEmpty)
        for stale in [first, second, third, fourth, unsupported] {
            #expect(!quick.present(.reveal, target: stale, store: store, clickedRow: true))
            #expect(!quick.present(.largeType, target: stale, store: store, clickedRow: true))
        }
        #expect(quick.selectedItemId == login.id)
        #expect(fixture.opens == 0)
        #expect(fixture.harness.engine.sshPrivateKeyCallCount == 0)
        #expect(fixture.harness.pasteboard.changeCount == before)
        let clicked = try #require(quick.rowTarget(for: other.id, store: store))
        try #require(quick.present(.reveal, target: clicked, store: store, clickedRow: true))
        let handoff = try #require(fixture.model.presentation.handoff)
        #expect(fixture.model.selectedItemId == other.id)
        try await store.lock()
        try await store.unlockWithPassword(fixture.harness.engine.expectedMasterPassword)
        fixture.focused = true
        fixture.menu.finishHandoff(handoff)
        let detail = try #require(VaultDetailAccess(store: store, model: fixture.model, id: other.id))
        #expect(!detail.primaryVisible)
    }

    @Test
    func exactPrimaryAndFallbackFieldsShareOneMaskWithTheEyeAndNeverCopy() async throws {
        let hidden = FfiVaultField(name: "PIN", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        var ssh = TestFixtures.sshKey(id: "ssh", name: "SSH")
        ssh.fields = [hidden]
        var history = TestFixtures.login(id: "history", name: "History", username: nil, password: nil)
        history.passwordHistory = [FfiVaultPasswordHistory(password: UUID().uuidString, lastUsedDate: nil)]
        let cases: [(FfiVaultItem, Bool, String?)] = [
            (TestFixtures.login(id: "login", name: "Login"), true, "password"),
            (TestFixtures.login(id: "api", name: "API", isApiCredential: true), true, "password"),
            (TestFixtures.card(id: "card", name: "Card"), true, "card-number"),
            (TestFixtures.login(id: "bare", name: "Bare", password: nil), false, "username"),
            (TestFixtures.identity(id: "identity", name: "Identity"), false, "ssn"),
            (TestFixtures.secureNote(id: "note", name: "Note", notes: "A=B", fields: [hidden]), false, "field-0"),
            (TestFixtures.secureNote(id: "empty", name: "Empty", notes: "A=B"), false, nil),
            (ssh, false, nil),
            (history, false, nil),
        ]
        let fixture = try await Fixture(cases.map { $0.0 })
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        let menu = fixture.menu
        let before = fixture.harness.pasteboard.changeCount
        let reveal = try key(.command)
        let large = try key([.command, .shift], letter: "P")
        for (item, primary, initial) in cases {
            model.selectedItemId = item.id
            let detail = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
            let masked = try #require(menu.target(id: item.id))
            #expect(masked.permits(.reveal) == primary)
            #expect(masked.permits(.largeType) == (initial != nil))
            #expect(!detail.primaryVisible)
            menu.perform(.largeType, on: masked, event: large)
            #expect(model.activeLargeTypeSelection(store: store)?.current.id == initial)
            #expect(!detail.primaryVisible)
            menu.perform(.largeType, on: masked, event: large)
            #expect(model.largeTypePage(store: store) == nil)
            menu.perform(.reveal, on: masked, event: reveal)
            #expect(detail.primaryVisible == primary)
            let revealed = try #require(menu.target(id: item.id))
            #expect(menu.primaryVisible(on: revealed) == primary)
            menu.perform(.largeType, on: revealed, event: large)
            #expect(model.activeLargeTypeSelection(store: store)?.current.id == initial)
            model.dismissLargeType()
            #expect(detail.primaryVisible == primary)
            menu.perform(.reveal, on: revealed, event: reveal)
            #expect(!detail.primaryVisible)
            detail.togglePrimary()
            #expect(detail.primaryVisible == primary)
            let current = try #require(menu.target(id: item.id))
            menu.perform(.reveal, on: current)
            #expect(!detail.primaryVisible)
            #expect(fixture.harness.pasteboard.changeCount == before)
        }
        #expect(fixture.harness.engine.sshPrivateKeyCallCount == 0)
    }

    @Test
    func onlyTheActualLargeTypePanelCanTakeFocusWithoutRemaskingTheDetail() async throws {
        let item = TestFixtures.login(id: "login", name: "Login")
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.selectedItemId = item.id
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        detail.togglePrimary()
        model.showSelectedItemInLargeType(store: store)
        menu.mainWindowResigned()
        #expect(!detail.primaryVisible)
        #expect(model.largeTypePage(store: store) == nil)

        detail.togglePrimary()
        model.showSelectedItemInLargeType(store: store)
        let panel = try #require(fixture.large.panel)
        menu.mainWindowResigned()
        menu.otherWindowFocused(panel)
        #expect(detail.primaryVisible)
        let page = try #require(model.largeTypePage(store: store))
        let settings = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        settings.isReleasedWhenClosed = false
        defer { settings.close() }
        let before = fixture.harness.pasteboard.changeCount
        menu.otherWindowFocused(settings)
        #expect(!detail.primaryVisible)
        #expect(model.largeTypePage(store: store) == nil)
        #expect(!model.copyLargeType(on: page, store: store, timestampSecs: 60))
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func quickAccessMasksManualRevealsButLargeTypePreservesThem() async throws {
        var card = TestFixtures.card(id: "card", name: "Card")
        card.reprompt = 1
        card.fields = [FfiVaultField(name: "Other", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)]
        let fixture = try await Fixture([card])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        let before = fixture.harness.pasteboard.changeCount
        model.selectedItemId = card.id
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: card.id))
        var code: VaultDetailAccess.InlineReveal?
        var hidden: VaultDetailAccess.InlineReveal?
        detail.toggleSecondary(&code)
        #expect(code == nil)
        let verified = try await fixture.verify()
        try #require(verified)
        detail.toggleSecondary(&code)
        detail.toggleSecondary(&hidden)
        detail.toggleSecondary(&hidden)
        #expect(detail.secondaryVisible(code))
        #expect(!detail.secondaryVisible(hidden))
        detail.toggleSecondary(&hidden)
        let show = try #require(LargeTypeRowMenu("card-code", access: detail))
        show.perform()
        let panel = try #require(fixture.large.panel)
        menu.mainWindowResigned()
        menu.otherWindowFocused(panel)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .securityCode)
        #expect(!detail.primaryVisible)
        #expect(detail.secondaryVisible(code))
        #expect(detail.secondaryVisible(hidden))
        panel.cancelOperation(nil)
        #expect(detail.secondaryVisible(code))

        let row = try await fixture.showQuick(card.id)
        #expect(!detail.secondaryVisible(code))
        #expect(!detail.secondaryVisible(hidden))
        try #require(fixture.quick.present(.reveal, target: row, store: store))
        let request = try #require(model.presentation.handoff)
        #expect(!request.requiresVerification)
        fixture.focused = true
        menu.finishHandoff(request)
        #expect(detail.primaryVisible)
        #expect(!detail.secondaryVisible(code))
        #expect(!detail.secondaryVisible(hidden))
        detail.toggleSecondary(&code)
        #expect(detail.secondaryVisible(code))
        menu.mainWindowResigned()
        #expect(!detail.secondaryVisible(code))
        #expect(!detail.primaryVisible)
        #expect(detail.canReadFields)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func quickAccessRetiresEnvironmentRowsAndSourceWithoutRevokingApproval() async throws {
        var item = TestFixtures.secureNote(id: "note", name: "Note", notes: "A=\(UUID().uuidString)")
        item.reprompt = 1
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = item.id
        let verified = try await fixture.verify()
        try #require(verified)
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        func note(retaining previous: EnvironmentNote? = nil) -> EnvironmentNote? {
            let content = ItemNotesContent.make(for: access, store: store, model: model, retaining: previous)
            guard case .environment(let note) = content else { return nil }
            return note
        }
        let rows = try #require(note())
        let source = try #require(note())
        let before = fixture.harness.pasteboard.changeCount
        try #require(rows.toggle(1))
        try #require(source.toggleSource())
        let visible = rows.rows.first?.value != nil && source.sourceText != nil
        #expect(visible)
        _ = try await fixture.showQuick(item.id)
        let retired = rows.rows.isEmpty && source.sourceText == nil
        #expect(retired)
        #expect(!rows.toggle(1))
        #expect(!source.toggleSource())
        let fresh = try #require(note(retaining: source))
        let masked = fresh.rows.count == 1 && fresh.rows.first?.value == nil && fresh.sourceText == nil
        #expect(masked)
        #expect(access.canReadFields)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func quickAccessHidesAnSSHKeyAndRejectsALateManualReveal() async throws {
        let item = TestFixtures.sshKey(id: "ssh", name: "SSH")
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        fixture.harness.engine.storedSshPrivateKeys = [item.id: UUID().uuidString]
        model.selectedItemId = item.id
        let before = fixture.harness.pasteboard.changeCount
        let shown = await model.revealSshPrivateKey(of: item, store: store)
        try #require(shown)
        let row = try await fixture.showQuick(item.id)
        #expect(fixture.quick.presentationActions(for: row, store: store).isEmpty)
        let masked = model.revealedSshPrivateKey(of: item, store: store) == nil
        #expect(masked)
        fixture.controller.dismiss()
        fixture.focused = true
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.sshPrivateKeyGate = gate
        let pending = Task { await model.revealSshPrivateKey(of: item, store: store) }
        try await gate.waitUntilEntered()
        fixture.controller.beginPresentation()
        gate.open()
        let accepted = await pending.value
        #expect(!accepted)
        let stillHidden = model.revealedSshPrivateKey(of: item, store: store) == nil
        #expect(stillHidden)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func onlyUsableTotpCanOfferALargeTypeActionAfterVerification(_ valid: Bool) async throws {
        var item = TestFixtures.login(
            id: "login", name: "Login", username: nil, password: nil,
            totp: valid ? String(repeating: "A", count: 16) : "!"
        )
        item.reprompt = 1
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu
        model.selectedItemId = item.id
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let before = fixture.harness.pasteboard.changeCount
        #expect(detail.largeTypeAction("totp") == nil)
        #expect(LargeTypeRowMenu("totp", access: detail) == nil)
        #expect(menu.target(id: item.id)?.permits(.largeType) == false)
        let row = try await fixture.showQuick(item.id)
        try #require(fixture.quick.present(.largeType, target: row, store: store))
        let request = try #require(model.presentation.handoff)
        #expect(request.requiresVerification)
        fixture.focused = true
        let verified = try await fixture.verify()
        try #require(verified)
        menu.finishHandoff(request, verified: verified)
        #expect((model.largeTypePage(store: store)?.isTotp == true) == valid)
        model.dismissLargeType()
        let target = try #require(menu.target(id: item.id))
        #expect(target.permits(.largeType) == valid)
        #expect((detail.largeTypeAction("totp") != nil) == valid)
        let command = LargeTypeRowMenu("totp", access: detail)
        #expect((command != nil) == valid)
        command?.perform()
        #expect((model.activeLargeTypeSelection(store: store)?.current == .totp) == valid)
        model.dismissLargeType()
        let fresh = try await fixture.showQuick(item.id)
        let actions = fixture.quick.presentationActions(for: fresh, store: store)
        let expected: [VaultPresentationAction] = valid ? [.largeType] : []
        #expect(actions == expected)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func maskingForASheetDoesNotCancelTheUnderlyingConfirmation() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        fixture.model.selectedItemId = login.id
        let menu = fixture.menu
        let masked = try #require(menu.target(id: login.id))
        menu.perform(.reveal, on: masked)
        let visible = try #require(menu.target(id: login.id))
        #expect(menu.primaryVisible(on: visible))
        menu.perform(.trash, on: visible)
        let prompt = try #require(menu.state.pending)
        fixture.focused = false
        menu.retirePresentation()
        #expect(!menu.primaryVisible(on: visible))
        #expect(menu.title(for: prompt) != nil)
        #expect(menu.state.pending == prompt)
        menu.cancel(prompt)
        #expect(fixture.store.items.count == 1)
    }

    @Test
    func editorSelectedTextModalAndReservedKeysCannotPresentOnTheMainWindow() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        model.selectedItemId = login.id
        let menu = fixture.menu
        let target = try #require(menu.target(id: login.id))
        let detail = try #require(VaultDetailAccess(store: fixture.store, model: model, id: login.id))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = try #require(window.contentView)
        content.addSubview(fixture.state.marker)
        let editor = NSTextView(frame: content.bounds)
        editor.string = "example"
        content.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        let count = fixture.harness.pasteboard.changeCount
        let reveal = try key(.command, windowNumber: window.windowNumber)
        let large = try key([.command, .shift], windowNumber: window.windowNumber)
        func blocked() {
            menu.perform(.reveal, on: target, event: reveal)
            menu.perform(.largeType, on: target, event: large)
            #expect(!detail.primaryVisible)
            #expect(model.largeTypePage(store: fixture.store) == nil)
        }
        blocked()
        editor.isEditable = false
        editor.isSelectable = true
        editor.setSelectedRange(NSRange(location: 0, length: 3))
        blocked()
        #expect(editor.selectedRange().length == 3)
        try #require(window.makeFirstResponder(nil))
        model.presentedEditorMode = .create(.login)
        blocked()
        model.presentedEditorMode = nil
        model.isGeneratorPresented = true
        blocked()
        model.isGeneratorPresented = false
        model.isNewFolderSheetPresented = true
        blocked()
        model.isNewFolderSheetPresented = false
        fixture.focused = false
        blocked()
        fixture.focused = true
        for event in [
            try key([.command, .option], letter: "l", windowNumber: window.windowNumber),
            try key(.command, repeated: true, windowNumber: window.windowNumber),
        ] {
            menu.perform(.reveal, on: target, event: event)
            menu.perform(.largeType, on: target, event: event)
            #expect(!detail.primaryVisible)
            #expect(model.largeTypePage(store: fixture.store) == nil)
        }
        menu.perform(.reveal, on: target, event: reveal)
        #expect(detail.primaryVisible)
        #expect(fixture.harness.pasteboard.changeCount == count)
        await menu.lock()
        #expect(fixture.store.status == .locked)
        #expect(!detail.primaryVisible)
    }

    @Test
    func quickAccessHandsInlineRevealToTheExactFocusedDetailOnce() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let card = TestFixtures.card(id: "card", name: "Card")
        let fixture = try await Fixture([login, card])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let quick = fixture.quick
        model.selectedSection = .logins
        model.searchQuery = login.name
        model.selectedItemId = login.id
        let old = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        old.togglePrimary()
        let row = try await fixture.showQuick(card.id)
        #expect(!old.primaryVisible)
        let before = fixture.harness.pasteboard.changeCount
        let search = NSTextView()
        search.isFieldEditor = true
        search.string = "example"
        quick.isSearchFocused = true
        let reveal = try key(.command)
        let controller = fixture.controller
        search.setSelectedRange(NSRange(location: 0, length: 1))
        #expect(controller.routeKeyDown(reveal, responder: search) === reveal)
        search.setSelectedRange(NSRange(location: 0, length: 0))
        quick.isSearchFocused = false
        #expect(controller.routeKeyDown(reveal, responder: search) === reveal)
        quick.isSearchFocused = true
        let repeated = try key(.command, repeated: true)
        #expect(controller.routeKeyDown(repeated, responder: search) == nil)
        model.isGeneratorPresented = true
        #expect(!quick.present(.reveal, target: row, store: store))
        model.isGeneratorPresented = false
        #expect(fixture.opens == 0)
        #expect(controller.routeKeyDown(reveal, responder: search) == nil)
        #expect(fixture.opens == 1)
        #expect(!quick.isPresented)
        #expect(quick.inputTarget(.search, in: store) == nil)
        #expect(!quick.present(.reveal, target: row, store: store))
        #expect(controller.retireForFocusLoss() == nil)
        #expect(model.selectedSection == .allItems)
        #expect(model.searchQuery.isEmpty)
        #expect(model.selectedItemId == card.id)
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: card.id))
        let request = try #require(model.presentation.handoff)
        fixture.menu.finishHandoff(request)
        #expect(!detail.primaryVisible)
        fixture.focused = true
        fixture.menu.finishHandoff(request)
        #expect(detail.primaryVisible)
        #expect(model.presentation.handoff == nil)
        let visible = try #require(fixture.menu.target(id: card.id))
        fixture.menu.perform(.reveal, on: visible, event: reveal)
        fixture.menu.finishHandoff(request)
        #expect(!detail.primaryVisible)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func quickAccessTransfersDirectlyToThePanelAndTheSecondChordClosesIt() async throws {
        let card = TestFixtures.card(id: "card", name: "Card")
        let fixture = try await Fixture([card])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        let retired = try await fixture.showQuick(card.id)
        let finish = try #require(fixture.controller.retireForFocusLoss())
        let current = try await fixture.showQuick(card.id)
        #expect(!fixture.quick.present(.largeType, target: retired, store: store))
        #expect(fixture.quick.presentationActions(for: current, store: store) == [.reveal, .largeType])
        let open = try key([.command, .shift], letter: "P")
        #expect(fixture.controller.routeKeyDown(open, responder: nil) == nil)
        #expect(fixture.opens == 0)
        #expect(!fixture.quick.isPresented)
        let panel = try #require(fixture.large.panel)
        finish()
        #expect(fixture.large.panel === panel)
        #expect(panel.sharingType == .none)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(model.activeLargeTypeSelection(store: store)?.current == .cardNumber)
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: card.id))
        let inline = try key(.command, windowNumber: panel.windowNumber)
        #expect(panel.route(inline) == nil)
        #expect(!detail.primaryVisible)
        let next = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: panel.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: UInt16(kVK_RightArrow)
        ))
        #expect(panel.route(next) == nil)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .expiration)
        let close = try key([.command, .shift], letter: "P", windowNumber: panel.windowNumber)
        #expect(panel.route(close) == nil)
        #expect(fixture.large.panel == nil)
        #expect(!detail.primaryVisible)
        #expect(model.largeTypePage(store: store) == nil)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func handoffUsesTheMainRepromptAndAnInvalidPasswordCancelsOnlyTheOldIntent() async throws {
        var login = TestFixtures.login(id: "login", name: "Login")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let row = try await fixture.showQuick(login.id)
        let before = fixture.harness.pasteboard.changeCount
        try #require(fixture.quick.present(.reveal, target: row, store: store))
        let request = try #require(model.presentation.handoff)
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        fixture.focused = true
        fixture.menu.finishHandoff(request)
        #expect(!detail.canReadFields)
        #expect(!detail.primaryVisible)
        #expect(fixture.quick.pendingReprompt == nil)
        model.repromptPassword = UUID().uuidString
        let invalid = await model.submitRepromptPassword(for: login, store: store)
        #expect(!invalid)
        fixture.menu.finishHandoff(request, verified: invalid)
        #expect(model.presentation.handoff == nil)
        let next = try await fixture.showQuick(login.id)
        try #require(fixture.quick.present(.largeType, target: next, store: store))
        let current = try #require(model.presentation.handoff)
        fixture.focused = true
        let verified = try await fixture.verify()
        try #require(verified)
        fixture.menu.finishHandoff(request, verified: verified)
        #expect(!detail.primaryVisible)
        #expect(model.largeTypePage(store: store) == nil)
        fixture.menu.finishHandoff(current, verified: verified)
        #expect(model.activeLargeTypeSelection(store: store)?.current.id == "password")
        model.dismissLargeType()
        let last = try await fixture.showQuick(login.id)
        try #require(fixture.quick.present(.reveal, target: last, store: store))
        let authorized = try #require(model.presentation.handoff)
        fixture.focused = true
        fixture.menu.finishHandoff(authorized)
        #expect(detail.primaryVisible)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 2)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    enum Interruption: CaseIterable, Sendable {
        case selection, metadata, content, lock, focus, cancel, reopen, store
    }

    @Test(arguments: Interruption.allCases, [false, true])
    func aLateVerificationCannotPresentAfterAnInterruptedHandoff(
        _ interruption: Interruption, biometric: Bool
    ) async throws {
        var login = TestFixtures.login(id: "login", name: "Login")
        login.reprompt = 1
        let fixture = try await Fixture([login, TestFixtures.card(id: "other", name: "Other")])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let row = try await fixture.showQuick(login.id)
        try #require(fixture.quick.present(.reveal, target: row, store: store))
        let request = try #require(model.presentation.handoff)
        fixture.focused = true
        fixture.menu.finishHandoff(request)
        let gate = TrashMoveGate()
        defer { gate.open() }
        if biometric {
            let deadline = ContinuousClock.now + .seconds(10)
            while !store.canVerifyWithBiometrics {
                guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
                try await Task.sleep(for: .milliseconds(10))
            }
            fixture.harness.keychainBackend.authenticationGate = { gate.pass() }
        } else {
            fixture.harness.engine.repromptGate = gate
        }
        let verification = Task { try await fixture.verify(biometric: biometric) }
        try await gate.waitUntilEntered()
        switch interruption {
        case .selection:
            model.selectedItemId = "other"
            model.selectedItemId = login.id
        case .metadata:
            fixture.harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .content:
            fixture.harness.engine.storedItems[0].login?.password = UUID().uuidString
            try store.reloadItemsFromSharedStorage()
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(fixture.harness.engine.expectedMasterPassword)
        case .focus:
            fixture.focused = false
            fixture.menu.retirePresentation()
            fixture.focused = true
        case .cancel:
            fixture.menu.cancelHandoff(request)
            #expect(model.presentation.handoff == nil)
        case .reopen:
            _ = try await fixture.showQuick(login.id)
            fixture.focused = true
        case .store:
            let peer = try await Fixture([login])
            defer { peer.cleanup() }
            #expect(peer.store.sessionEpoch == store.sessionEpoch)
            _ = model.selectedItem(in: peer.store)
            _ = model.selectedItem(in: store)
        }
        let before = fixture.harness.pasteboard.changeCount
        gate.open()
        let verified = try await verification.value
        fixture.menu.finishHandoff(request, verified: verified)
        let detail = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        if interruption == .cancel {
            #expect(!verified)
            #expect(!detail.canReadFields)
        }
        #expect(!detail.primaryVisible)
        #expect(model.largeTypePage(store: store) == nil)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func metadataKeepsApprovalButRetiresTheMaskAndEveryOldAction() async throws {
        let hidden = FfiVaultField(name: "Other", fieldType: .hidden, value: UUID().uuidString, linkedId: nil)
        var login = TestFixtures.login(id: "protected", name: "Protected", fields: [hidden])
        login.reprompt = 1
        let fixture = try await Fixture([login, TestFixtures.card(id: "other", name: "Other")])
        defer { fixture.cleanup() }
        let store = fixture.store
        let model = fixture.model
        model.selectedItemId = login.id
        let menu = fixture.menu
        let locked = try #require(menu.target(id: login.id))
        #expect(!locked.permits(.reveal))
        #expect(!locked.permits(.largeType))
        let verified = try await fixture.verify()
        try #require(verified)
        let before = fixture.harness.pasteboard.changeCount
        for index in 0..<2 {
            let detail = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
            var manual: VaultDetailAccess.InlineReveal?
            detail.toggleSecondary(&manual)
            #expect(detail.secondaryVisible(manual))
            detail.togglePrimary()
            #expect(detail.primaryVisible)
            let visible = try #require(menu.target(id: login.id))
            menu.perform(.largeType, on: visible)
            let page = try #require(model.largeTypePage(store: store))
            fixture.harness.engine.storedItems[1].name += "x"
            try store.reloadItemsFromSharedStorage()
            #expect(detail.primaryVisible)
            #expect(detail.secondaryVisible(manual))
            #expect(model.largeTypePage(store: store) == page)
            if index == 0 {
                fixture.harness.engine.storedItems[0].favorite.toggle()
            } else {
                fixture.harness.engine.storedItems[0].folderId = "work"
            }
            try store.reloadItemsFromSharedStorage()
            let fresh = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
            #expect(fresh.canReadFields)
            #expect(!fresh.primaryVisible)
            #expect(!detail.primaryVisible)
            #expect(!fresh.secondaryVisible(manual))
            #expect(!detail.secondaryVisible(manual))
            detail.toggleSecondary(&manual)
            #expect(!fresh.secondaryVisible(manual))
            detail.togglePrimary()
            menu.perform(.reveal, on: visible)
            menu.perform(.largeType, on: visible)
            #expect(!fresh.primaryVisible)
            #expect(model.largeTypePage(store: store) == nil)
            #expect(!model.copyLargeType(on: page, store: store, timestampSecs: 60))
        }
        let current = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        current.togglePrimary()
        model.selectedItemId = "other"
        model.selectedItemId = login.id
        let again = try await fixture.verify()
        try #require(again)
        let fresh = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        current.togglePrimary()
        menu.perform(.reveal, on: locked)
        #expect(!fresh.primaryVisible)
        #expect(!current.primaryVisible)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }
}
