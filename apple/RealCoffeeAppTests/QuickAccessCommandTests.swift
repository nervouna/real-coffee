import AppKit
import Carbon
import RealCoffeeKit
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct QuickAccessCommandTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let quick = QuickAccessViewModel()
        let state = VaultMenuState()
        var store: VaultStore { harness.store }
        var focused = false
        var windows = 0
        var opened: [URL] = []
        lazy var controller = QuickAccessPanelController(store: store, viewModel: quick, mainModel: model)

        init(_ items: [FfiVaultItem]) async throws {
            harness.engine.storedItems = items
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: "fixture@example.invalid",
                masterPassword: harness.engine.expectedMasterPassword
            )
            quick.onOpenMainWindow = { [weak self] in self?.windows += 1 }
            quick.onOpenWebsite = { [weak self] url in self?.opened.append(url) }
        }

        func menu(_ window: VaultMenuState? = nil) -> VaultMenuContext {
            VaultMenuContext(
                store: store, model: model, state: window ?? state,
                openWebsite: { [weak self] url in self?.opened.append(url) }
            ) { [weak self] in
                self?.focused == true
            }
        }

        func show(_ id: String? = nil) async {
            focused = false
            controller.beginPresentation()
            await quick.prepareForPresentation(store: store)
            if let id { quick.selectedItemId = id }
        }

        func send(_ event: NSEvent, responder: NSResponder? = nil) -> Bool {
            controller.routeKeyDown(event, responder: responder) == nil
        }

        func verify() async throws -> Bool {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = harness.engine.expectedMasterPassword
            return await model.submitRepromptPassword(for: item, store: store)
        }

        func cleanup() {
            controller.dismiss()
            harness.cleanup()
        }
    }

    private func key(
        _ code: Int, _ characters: String,
        _ flags: NSEvent.ModifierFlags = .command, repeated: Bool = false
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: repeated, keyCode: UInt16(code)
        ))
    }

    @Test(arguments: [false, true])
    func openWebsiteUsesTheSameEligibleAddressExactlyOnce(_ api: Bool) async throws {
        let other = TestFixtures.login(id: "other", name: "Other", uri: "https://other.invalid")
        let login = TestFixtures.login(
            id: "one", name: "One", uri: "https://one.invalid/path", isApiCredential: api
        )
        let fixture = try await Fixture([other, login])
        defer { fixture.cleanup() }
        let model = fixture.model
        model.selectedItemId = other.id
        let before = fixture.harness.pasteboard.changeCount
        let open = try key(kVK_ANSI_O, "o")
        let repeated = try key(kVK_ANSI_O, "o", .command, repeated: true)
        await fixture.show(login.id)
        #expect(fixture.send(repeated))
        #expect(fixture.opened.isEmpty)
        #expect(fixture.send(open))
        #expect(!fixture.send(open))
        #expect(fixture.windows == 0)
        #expect(!fixture.quick.isPresented)
        #expect(model.selectedItemId == other.id)
        #expect(fixture.opened.map(\.host) == ["one.invalid"])
        fixture.focused = true
        model.selectedItemId = login.id
        let menu = fixture.menu()
        let item = try #require(menu.target(id: login.id))
        var address: URL?
        menu.perform(.website, on: item) { address = $0 }
        #expect(address == fixture.opened.first)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func aProtectedLinkDoesNotAdvertiseAnEndpointBeforeVerification() async throws {
        var endpoint = TestFixtures.login(
            id: "endpoint", name: "Endpoint", username: nil, uri: "https://one.invalid", isApiCredential: true
        )
        var missing = TestFixtures.login(
            id: "missing", name: "Missing", username: nil, notes: "https://fallback.invalid", isApiCredential: true
        )
        var invalid = TestFixtures.login(id: "bad", name: "Bad", uri: "custom://untrusted.invalid")
        endpoint.reprompt = 1
        missing.reprompt = 1
        invalid.reprompt = 1
        let fixture = try await Fixture([endpoint, missing, invalid])
        defer { fixture.cleanup() }
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        for item in [missing, invalid, endpoint] {
            fixture.model.selectedItemId = item.id
            await fixture.show(item.id)
            let quick = fixture.quick
            let original = try #require(quick.commandTarget(in: store))
            #expect(quick.websiteAction(for: original, store: store) == .verify)
            #expect(quick.canPerform(.website, target: original, store: store))
            let verified = try await fixture.verify()
            try #require(verified)
            #expect(!quick.perform(.website, target: original, store: store))
            let current = try #require(quick.commandTarget(in: store))
            let eligible = item.id == endpoint.id
            #expect(quick.websiteAction(for: current, store: store) == (eligible ? .endpoint : nil))
            #expect(quick.perform(.website, target: current, store: store) == eligible)
        }
        #expect(fixture.windows == 0)
        #expect(fixture.opened.map(\.host) == ["one.invalid"])
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func missingUnsafeAndUnselectedResultsHaveNoFallback() async throws {
        let addresses: [String?] = [
            nil, "", "http:///", "file:///tmp/example", "mailto:test@example.invalid",
            "https://user:pass@example.invalid", "https://example.invalid/bad path", "custom://example.invalid",
        ]
        let items = addresses.enumerated().map { index, address in
            TestFixtures.login(id: "login-\(index)", name: "Login \(index)", uri: address)
        }
        let fixture = try await Fixture(items)
        defer { fixture.cleanup() }
        let quick = fixture.quick
        await fixture.show()
        let open = try key(kVK_ANSI_O, "o")
        let before = fixture.harness.pasteboard.changeCount
        for item in items {
            quick.selectedItemId = item.id
            let target = try #require(quick.commandTarget(in: fixture.store))
            #expect(!quick.canPerform(.website, target: target, store: fixture.store))
            #expect(fixture.send(open))
            #expect(quick.isPresented)
        }
        let edit = try key(kVK_ANSI_E, "e")
        let transfer = try key(kVK_Return, "\r", .shift)
        let copy = try key(kVK_Return, "\r", [])
        quick.updateSearchQuery("No Matching Result", in: fixture.store)
        for id in [nil, "missing"] as [String?] {
            quick.selectedItemId = id
            for event in [open, edit, transfer, copy] {
                _ = fixture.send(event)
                #expect(quick.isPresented)
                #expect(fixture.model.presentation.handoff == nil)
            }
        }
        #expect(fixture.windows == 0)
        #expect(fixture.opened.isEmpty)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func freshImplicitResultsMatchTheFooterAndKeysAfterSync(_ useFooter: Bool) async throws {
        let fixture = try await Fixture([])
        defer { fixture.cleanup() }
        let quick = fixture.quick
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        let first = TestFixtures.login(id: "first", name: "Zulu", uri: "https://first.invalid")
        let second = TestFixtures.login(id: "second", name: "Alpha", uri: "https://second.invalid")
        let open = try key(kVK_ANSI_O, "o")
        for command in [VaultWindowCommand.website, .openInMainWindow] {
            fixture.harness.engine.storedItems = []
            try store.reloadItemsFromSharedStorage()
            await fixture.show()
            let empty = try #require(quick.commandTarget(in: store))
            fixture.harness.engine.storedItems = [first]
            try store.reloadItemsFromSharedStorage()
            #expect(quick.selectedItemId == nil)
            let stale = try #require(quick.commandTarget(in: store))
            #expect(quick.canPerform(command, target: stale, store: store))
            #expect(!quick.perform(command, target: empty, store: store))
            fixture.harness.engine.storedItems = [second, first]
            try store.reloadItemsFromSharedStorage()
            store.recordUsage(for: second.id)
            #expect(quick.selectedItem(in: store)?.id == second.id)
            #expect(!quick.perform(command, target: stale, store: store))
            let current = try #require(quick.commandTarget(in: store))
            #expect(quick.canPerform(command, target: current, store: store))
            if useFooter {
                #expect(quick.perform(command, target: current, store: store))
            } else {
                let transfer = try key(kVK_Return, "\r", .shift)
                #expect(fixture.send(command == .website ? open : transfer))
            }
            #expect(!quick.isPresented)
        }
        fixture.focused = true
        let request = try #require(fixture.model.presentation.handoff)
        fixture.menu().finishHandoff(request)
        #expect(fixture.model.selectedItemId == second.id)
        #expect(fixture.windows == 1)
        #expect(fixture.opened.map(\.host) == ["second.invalid"])
        #expect(fixture.harness.pasteboard.changeCount == before)
        fixture.harness.engine.storedItems = []
        try store.reloadItemsFromSharedStorage()
        await fixture.show()
        fixture.harness.engine.storedItems = [first]
        try store.reloadItemsFromSharedStorage()
        #expect(quick.selectedItemId == nil)
        let copy = try key(useFooter ? kVK_ANSI_C : kVK_Return, useFooter ? "c" : "\r", useFooter ? .command : [])
        #expect(fixture.send(copy))
        #expect(!fixture.send(copy))
        #expect(store.frecency[first.id]?.useCount == 1)
        #expect(fixture.harness.pasteboard.changeCount > before)
    }

    @Test(arguments: VaultCopyShortcut.allCases)
    func onlyANoneditingCommandCanCopyAnImplicitResult(_ shortcut: VaultCopyShortcut) async throws {
        let fixture = try await Fixture([])
        defer { fixture.cleanup() }
        await fixture.show()
        let quick = fixture.quick
        let store = fixture.store
        let panel = NSView()
        let copy = try key(kVK_ANSI_C, "c", shortcut.modifiers)
        let held = try key(kVK_ANSI_C, "c", shortcut.modifiers, repeated: true)
        let before = fixture.harness.pasteboard.changeCount
        #expect(!fixture.send(copy, responder: panel))
        let card = TestFixtures.card(id: UUID().uuidString, name: UUID().uuidString)
        fixture.harness.engine.storedItems = [card]
        try store.reloadItemsFromSharedStorage()
        try #require(quick.selectedRow(in: store)?.version.itemId == card.id)
        #expect(fixture.send(held, responder: panel))
        let text = NSTextView()
        text.isEditable = false
        text.isSelectable = true
        text.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(!fixture.send(copy, responder: text))
        text.isFieldEditor = true
        #expect(!fixture.send(copy, responder: text))
        quick.isSearchFocused = true
        #expect(!fixture.send(copy))
        #expect(!fixture.send(copy, responder: panel))
        #expect(!fixture.send(copy, responder: text))
        #expect(quick.selectedItemId == nil)
        #expect(fixture.harness.pasteboard.changeCount == before)

        quick.isSearchFocused = false
        #expect(fixture.send(copy, responder: panel))
        #expect(!fixture.send(copy, responder: panel))
        #expect(store.frecency[card.id]?.useCount == 1)
        #expect(fixture.harness.pasteboard.changeCount > before)
    }

    @Test
    func searchFocusOnlySelectsTheStillHighlightedResult() async throws {
        let fixture = try await Fixture([])
        defer { fixture.cleanup() }
        await fixture.show()
        let quick = fixture.quick
        let store = fixture.store
        let first = TestFixtures.login(id: UUID().uuidString, name: UUID().uuidString)
        let second = TestFixtures.login(id: UUID().uuidString, name: UUID().uuidString)
        fixture.harness.engine.storedItems = [first, second]
        try store.reloadItemsFromSharedStorage()
        let initial = try #require(quick.selectedRow(in: store))
        let other = initial.version.itemId == first.id ? second.id : first.id
        store.recordUsage(for: other)
        let current = try #require(quick.selectedRow(in: store))
        try #require(current.version.itemId == other)
        try #require(quick.isCurrent(initial, store: store))
        let before = fixture.harness.pasteboard.changeCount
        let copy = try key(kVK_ANSI_C, "c")
        let search = NSTextView()
        search.isFieldEditor = true
        search.string = UUID().uuidString
        quick.isSearchFocused = true
        quick.selectImplicitResult(initial, store: store)
        #expect(quick.selectedItemId == nil)
        #expect(!fixture.send(copy, responder: search))
        quick.selectImplicitResult(current, store: store)
        #expect(quick.selectedItemId == other)
        #expect(!fixture.send(copy))
        search.setSelectedRange(NSRange(location: 0, length: 1))
        #expect(!fixture.send(copy, responder: search))
        #expect(fixture.harness.pasteboard.changeCount == before)
        search.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(fixture.send(copy, responder: search))
        #expect(store.frecency[other]?.useCount == 2)
        #expect(fixture.harness.pasteboard.changeCount > before)
    }

    @Test(arguments: [false, true])
    func firstDownAdvancesFromAnImplicitHighlightAndRecoversAMissingSelection(_ control: Bool) async throws {
        let fixture = try await Fixture([])
        defer { fixture.cleanup() }
        await fixture.show()
        let quick = fixture.quick
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        let down: NSEvent
        if control {
            down = try key(kVK_ANSI_N, "n", .control)
        } else {
            down = try key(kVK_DownArrow, "", [])
        }
        let copy = try key(kVK_ANSI_C, "c")
        let items = (0..<3).map { _ in TestFixtures.login(id: UUID().uuidString, name: UUID().uuidString) }
        fixture.harness.engine.storedItems = items
        try store.reloadItemsFromSharedStorage()
        let ids = quick.searchResults(in: store).map(\.id)
        try #require(ids.count == 3)
        try #require(quick.selectedItemId == nil)
        let highlight = try #require(quick.selectedRow(in: store))
        #expect(highlight.version.itemId == ids[0])
        #expect(fixture.send(down))
        #expect(quick.selectedItemId == ids[1])
        quick.selectImplicitResult(highlight, store: store)
        #expect(quick.selectedItemId == ids[1])

        fixture.harness.engine.storedItems = items.filter { $0.id != ids[1] }
        try store.reloadItemsFromSharedStorage()
        #expect(quick.selectedRow(in: store) == nil)
        #expect(!fixture.send(copy))
        #expect(fixture.send(down))
        #expect(quick.selectedItemId == ids[0])
        try await store.lock()
        #expect(!fixture.send(copy))
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func theClickedRowWinsOnlyWhileItsExactTargetIsCurrent() async throws {
        let first = TestFixtures.login(id: "first", name: "First", uri: "https://first.invalid")
        let second = TestFixtures.login(id: "second", name: "Second", uri: "https://second.invalid")
        let fixture = try await Fixture([first, second])
        defer { fixture.cleanup() }
        let store = fixture.store
        let quick = fixture.quick
        await fixture.show(first.id)
        let before = fixture.harness.pasteboard.changeCount
        let clicked = try #require(quick.rowTarget(for: second.id, store: store))
        let stale = try #require(quick.commandTarget(in: store, row: clicked))
        fixture.harness.engine.storedItems[1].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(!quick.perform(.website, target: stale, store: store, clickedRow: true))
        #expect(quick.selectedItemId == first.id)
        let current = try #require(quick.rowTarget(for: second.id, store: store))
        let target = try #require(quick.commandTarget(in: store, row: current))
        #expect(!quick.perform(.website, target: target, store: store))
        #expect(quick.perform(.website, target: target, store: store, clickedRow: true))
        #expect(quick.selectedItemId == second.id)
        #expect(fixture.opened.map(\.host) == ["second.invalid"])
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func navigationThenShiftReturnHandsOffOnlyTheExactRowOnFocus(_ keypad: Bool) async throws {
        let fixture = try await Fixture([
            TestFixtures.login(id: "one", name: "First"),
            TestFixtures.login(id: "two", name: "Second"),
        ])
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu()
        let quick = fixture.quick
        let store = fixture.store
        model.selectedSection = .cards
        model.searchQuery = "old"
        await fixture.show()
        let ids = quick.searchResults(in: store).map(\.id)
        try #require(ids.count == 2)
        let typed = try key(kVK_ANSI_F, "f", [])
        #expect(!fixture.send(typed))
        let input = try #require(quick.inputTarget(.search, in: store))
        quick.updateSearchQuery("Second", in: store, from: input)
        #expect(quick.selectedItemId == "two")
        quick.updateSearchQuery("", in: store, from: input)
        let before = fixture.harness.pasteboard.changeCount
        for (event, id) in [
            (try key(kVK_DownArrow, "", []), ids[1]), (try key(kVK_ANSI_P, "p", .control), ids[0]),
            (try key(kVK_ANSI_N, "n", .control), ids[1]), (try key(kVK_UpArrow, "", []), ids[0]),
            (try key(kVK_DownArrow, "", []), ids[1]),
        ] {
            #expect(fixture.send(event))
            #expect(quick.selectedItemId == id)
        }
        let transfer = try key(keypad ? kVK_ANSI_KeypadEnter : kVK_Return, keypad ? "\u{3}" : "\r", .shift)
        #expect(fixture.send(transfer))
        #expect(!fixture.send(transfer))
        #expect(!quick.isPresented)
        #expect(fixture.windows == 1)
        let request = try #require(model.presentation.handoff)
        menu.finishHandoff(request)
        #expect(model.selectedItemId == nil)
        fixture.focused = true
        menu.finishHandoff(request)
        #expect(model.selectedItemId == ids[1])
        #expect(model.selectedSection == .allItems)
        #expect(model.searchQuery.isEmpty)
        #expect(model.presentation.handoff == nil)
        model.selectedItemId = ids[0]
        menu.finishHandoff(request)
        #expect(model.selectedItemId == ids[0])
        #expect(fixture.harness.pasteboard.changeCount == before)
        await fixture.show(ids[1])
        let copy = try key(keypad ? kVK_ANSI_KeypadEnter : kVK_Return, keypad ? "\u{3}" : "\r", [])
        #expect(fixture.send(copy))
        #expect(!fixture.send(copy))
        #expect(fixture.harness.pasteboard.changeCount > before)
        #expect(store.frecency[ids[1]]?.useCount == 1)
        #expect(fixture.windows == 1)
    }

    @Test
    func quickAccessReopensHiddenDetailsOnlyForTheCurrentHandoff() async throws {
        var item = TestFixtures.login(id: "login", name: "Login")
        item.reprompt = 1
        let fixture = try await Fixture([item])
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu()
        model.bindNavigation(to: fixture.store)
        model.selectedItemId = item.id
        fixture.focused = true
        menu.toggleDetails?()
        await fixture.show(item.id)
        let open = try key(kVK_Return, "\r", .shift)
        try #require(fixture.send(open))
        let transfer = try #require(model.presentation.handoff)
        menu.finishHandoff(transfer)
        #expect(menu.visibleDetail?.id == nil)
        fixture.focused = true
        menu.finishHandoff(transfer)
        #expect(menu.visibleDetail?.id == item.id)
        #expect(menu.target(id: item.id)?.authorized == false)
        #expect(!menu.canNavigate(.back))
        menu.toggleDetails?()
        await fixture.show(item.id)
        let reveal = try key(kVK_ANSI_P, "p")
        try #require(fixture.send(reveal))
        fixture.focused = true
        let prompt = try #require(model.presentation.handoff)
        try #require(prompt.requiresVerification)
        #expect(menu.visibleDetail?.id == item.id)
        menu.toggleDetails?()
        #expect(model.presentation.handoff == nil)
        menu.toggleDetails?()
        let verified = try await fixture.verify()
        try #require(verified)
        menu.finishHandoff(prompt, verified: true)
        #expect(model.presentation.primary == nil)
        #expect(fixture.windows == 2)
        #expect(fixture.harness.pasteboard.string(forType: .string) == nil)
    }

    @Test
    func editNewAndGeneratorUseTheFocusedMainCommandsOnce() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let other = TestFixtures.card(id: "card", name: "Card")
        let fixture = try await Fixture([login, other])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        let menu = fixture.menu()
        model.selectedItemId = other.id
        await fixture.show(login.id)
        let edit = try key(kVK_ANSI_E, "e")
        #expect(fixture.send(edit))
        let editing = try #require(model.presentation.handoff)
        #expect(model.presentedEditorMode == nil)
        fixture.focused = true
        menu.finishHandoff(editing)
        let editor = try #require(model.presentedEditorMode)
        #expect(editor.access?.target.version == store.itemVersion(for: login.id))
        #expect(editor.access?.canReadFields == true)
        #expect(editor.draft.isEditing)
        model.presentedEditorMode = nil
        menu.finishHandoff(editing)
        #expect(model.presentedEditorMode == nil)
        model.selectedSection = .cards
        await fixture.show(login.id)
        fixture.quick.updateSearchQuery("missing", in: store)
        let create = try key(kVK_ANSI_N, "n")
        #expect(fixture.send(create))
        let newItem = try #require(model.presentation.handoff)
        fixture.focused = true
        menu.finishHandoff(newItem)
        #expect(model.presentedEditorMode?.draft.cipherType == .card)
        #expect(model.presentedEditorMode?.draft.isEditing == false)
        model.presentedEditorMode = nil
        menu.finishHandoff(newItem)
        #expect(model.presentedEditorMode == nil)
        await fixture.show(login.id)
        let generator = try key(kVK_ANSI_G, "g")
        #expect(fixture.send(generator))
        let generate = try #require(model.presentation.handoff)
        fixture.focused = true
        menu.finishHandoff(generate)
        #expect(model.isGeneratorPresented)
        model.isGeneratorPresented = false
        menu.finishHandoff(generate)
        #expect(!model.isGeneratorPresented)
        #expect(fixture.windows == 3)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func protectedEditAndWebsiteUseTheMainGateAndRejectEarlierApproval(_ edit: Bool) async throws {
        var login = TestFixtures.login(id: "login", name: "Login", uri: "https://protected.invalid")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let menu = fixture.menu()
        let before = fixture.harness.pasteboard.changeCount
        let event = try key(edit ? kVK_ANSI_E : kVK_ANSI_O, edit ? "e" : "o")
        for attempt in 0..<3 {
            await fixture.show(login.id)
            #expect(fixture.send(event))
            fixture.focused = true
            let window = try #require(model.presentation.handoff)
            menu.finishHandoff(window)
            let prompt = try #require(model.presentation.handoff)
            #expect(prompt.requiresVerification)
            #expect(prompt.target?.version == fixture.store.itemVersion(for: login.id))
            #expect(model.presentedEditorMode == nil)
            #expect(fixture.opened.isEmpty)
            if attempt == 0 {
                menu.cancelHandoff(prompt)
                #expect(model.presentation.handoff == nil)
                continue
            }
            let verified = try await fixture.verify()
            try #require(verified)
            if attempt == 1 {
                model.endDetailReveal()
                menu.finishHandoff(prompt, verified: verified)
                #expect(fixture.opened.isEmpty)
                #expect(model.presentedEditorMode == nil)
                continue
            }
            menu.finishHandoff(prompt, verified: verified)
            menu.finishHandoff(prompt, verified: verified)
            #expect((model.presentedEditorMode != nil) == edit)
            #expect(fixture.opened.count == (edit ? 0 : 1))
            #expect(model.presentation.handoff == nil)
        }
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func staleFooterRowsAndOldPanelFocusCannotTransferOrLaunch() async throws {
        let login = TestFixtures.login(id: "one", name: "One", uri: "https://one.invalid")
        let other = TestFixtures.login(id: "two", name: "Two")
        let fixture = try await Fixture([login, other])
        defer { fixture.cleanup() }
        await fixture.show(login.id)
        let quick = fixture.quick
        let store = fixture.store
        let before = fixture.harness.pasteboard.changeCount
        let original = try #require(quick.commandTarget(in: store))
        quick.selectedItemId = other.id
        quick.selectedItemId = login.id
        let second = try #require(quick.commandTarget(in: store))
        quick.updateSearchQuery("Two", in: store)
        quick.updateSearchQuery("One", in: store)
        let third = try #require(quick.commandTarget(in: store))
        fixture.model.endDetailReveal()
        let fourth = try #require(quick.commandTarget(in: store))
        fixture.harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        fixture.harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let current = try #require(quick.commandTarget(in: store))
        for stale in [original, second, third, fourth] {
            for command in VaultWindowCommand.allCases {
                #expect(!quick.perform(command, target: stale, store: store))
            }
        }
        let finish = try #require(fixture.controller.retireForFocusLoss())
        let open = try key(kVK_ANSI_O, "o")
        #expect(!fixture.send(open))
        await fixture.show(login.id)
        finish()
        #expect(!quick.perform(.website, target: current, store: store))
        #expect(fixture.windows == 0)
        #expect(fixture.opened.isEmpty)
        #expect(quick.isPresented)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func promptsSelectedTextAndEditorsKeepTheirKeys() async throws {
        var login = TestFixtures.login(id: "one", name: "One", uri: "https://one.invalid")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        await fixture.show(login.id)
        let quick = fixture.quick
        let model = fixture.model
        let before = fixture.harness.pasteboard.changeCount
        let commands = try [
            key(kVK_ANSI_O, "o"), key(kVK_ANSI_E, "e"), key(kVK_ANSI_N, "n"),
            key(kVK_ANSI_G, "g"), key(kVK_Return, "\r", .shift),
        ]
        let text = NSTextView()
        text.string = "example"
        text.isFieldEditor = true
        text.setSelectedRange(NSRange(location: 0, length: 1))
        quick.isSearchFocused = true
        for event in commands {
            #expect(!fixture.send(event, responder: text))
        }
        text.setSelectedRange(NSRange(location: 0, length: 0))
        quick.isSearchFocused = false
        for event in commands {
            #expect(!fixture.send(event, responder: text))
        }
        let target = try #require(quick.commandTarget(in: fixture.store))
        model.presentedEditorMode = .create(.login)
        let draft = model.presentedEditorMode?.draft
        for command in VaultWindowCommand.allCases {
            #expect(!quick.perform(command, target: target, store: fixture.store))
        }
        #expect(model.presentedEditorMode?.draft === draft)
        model.presentedEditorMode = nil
        let primary = try key(kVK_Return, "\r", [])
        #expect(fixture.send(primary))
        let prompt = try #require(quick.pendingReprompt)
        for event in commands {
            _ = fixture.send(event)
            #expect(quick.pendingReprompt == prompt)
            #expect(!quick.perform(.openInMainWindow, target: target, store: fixture.store))
        }
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 0)
        let escape = try key(kVK_Escape, "\u{1b}", [])
        #expect(fixture.send(escape))
        #expect(quick.pendingReprompt == nil)
        #expect(fixture.windows == 0)
        #expect(fixture.opened.isEmpty)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func aProtectedCommandCannotFollowAReplacementWhileVerificationIsHeld(_ edit: Bool) async throws {
        var login = TestFixtures.login(id: "one", name: "One", uri: "https://one.invalid")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let menu = fixture.menu()
        await fixture.show(login.id)
        let before = fixture.harness.pasteboard.changeCount
        let event = try key(edit ? kVK_ANSI_E : kVK_ANSI_O, edit ? "e" : "o")
        #expect(fixture.send(event))
        fixture.focused = true
        let request = try #require(model.presentation.handoff)
        menu.finishHandoff(request)
        let prompt = try #require(model.presentation.handoff)
        try #require(prompt.requiresVerification)
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.repromptGate = gate
        let verification = Task { try await fixture.verify() }
        try await gate.waitUntilEntered()
        fixture.harness.engine.storedItems[0].login?.uris = [
            FfiVaultLoginUri(uri: "https://two.invalid", matchType: nil),
        ]
        try store.reloadItemsFromSharedStorage()
        fixture.harness.engine.storedItems[0] = login
        try store.reloadItemsFromSharedStorage()
        gate.open()
        let verified = try await verification.value
        #expect(!verified)
        menu.finishHandoff(prompt, verified: verified)
        #expect(model.presentation.handoff == nil)
        #expect(!model.isRevealed(login, store: store))
        #expect(model.presentedEditorMode == nil)
        #expect(fixture.opened.isEmpty)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test
    func escapeCancelsTheHeldCopyWithoutSubmittingOrReusingItsInput() async throws {
        var login = TestFixtures.login(id: "one", name: "One")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        await fixture.show()
        let quick = fixture.quick
        let store = fixture.store
        quick.updateSearchQuery("One", in: store)
        let before = fixture.harness.pasteboard.changeCount
        let copy = try key(kVK_Return, "\r", [])
        #expect(fixture.send(copy))
        let password = try #require(quick.inputTarget(.password, in: store))
        quick.repromptPassword = fixture.harness.engine.expectedMasterPassword
        let transfer = try key(kVK_Return, "\r", .shift)
        #expect(fixture.send(transfer))
        #expect(fixture.windows == 0)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 0)
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.repromptGate = gate
        let verification = Task { await quick.submitRepromptPassword(store: store) }
        try await gate.waitUntilEntered()
        let escape = try key(kVK_Escape, "\u{1b}", [])
        #expect(fixture.send(escape))
        #expect(quick.isPresented)
        #expect(quick.pendingReprompt == nil)
        #expect(quick.repromptPassword.isEmpty)
        #expect(!quick.isCurrent(password, store: store))
        quick.updateSearchQuery(UUID().uuidString, in: store, from: password)
        #expect(quick.searchQuery == "One")
        gate.open()
        let copied = await verification.value
        #expect(!copied)
        #expect(fixture.harness.pasteboard.changeCount == before)
        #expect(fixture.send(escape))
        #expect(!quick.isPresented)
    }

    enum Interruption: CaseIterable, Sendable {
        case selection, metadata, lock, focus, editor, panel, bootstrap, store
    }

    @Test(arguments: Interruption.allCases)
    func aWaitingEditNeverRunsAgainstReplacementDataOrAnUnrelatedWindow(_ change: Interruption) async throws {
        let login = TestFixtures.login(id: "one", name: "One")
        let other = TestFixtures.login(id: "two", name: "Two")
        let fixture = try await Fixture([login, other])
        defer { fixture.cleanup() }
        let menu = fixture.menu()
        let model = fixture.model
        let store = fixture.store
        model.selectedItemId = other.id
        await fixture.show(login.id)
        let edit = try key(kVK_ANSI_E, "e")
        #expect(fixture.send(edit))
        let waiting = try #require(model.presentation.handoff)
        let before = fixture.harness.pasteboard.changeCount
        switch change {
        case .selection:
            model.selectedItemId = login.id
            model.selectedItemId = other.id
        case .metadata:
            fixture.harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
        case .lock:
            try await store.lock()
            try await store.unlockWithPassword(fixture.harness.engine.expectedMasterPassword)
        case .focus:
            menu.retirePresentation()
        case .editor:
            model.isGeneratorPresented = true
            menu.finishHandoff(waiting)
            model.isGeneratorPresented = false
        case .panel:
            await fixture.show(login.id)
        case .bootstrap:
            try await store.bootstrap()
        case .store:
            let peer = try await Fixture([login, other])
            defer { peer.cleanup() }
            #expect(peer.store.sessionEpoch == store.sessionEpoch)
            _ = model.selectedItem(in: peer.store)
            _ = model.selectedItem(in: store)
        }
        fixture.focused = true
        menu.finishHandoff(waiting)
        model.isGeneratorPresented = false
        fixture.menu().finishHandoff(waiting)
        #expect(model.presentation.handoff == nil)
        #expect(model.selectedItemId == other.id)
        #expect(model.presentedEditorMode == nil)
        #expect(fixture.opened.isEmpty)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [VaultWindowCommand.openInMainWindow, .edit, .create, .generator, .website])
    func aColdWindowNeedsAFreshCommandAfterBootstrapping(_ command: VaultWindowCommand) async throws {
        var login = TestFixtures.login(id: "one", name: "One", uri: "https://one.invalid")
        login.reprompt = 1
        let fixture = try await Fixture([login])
        defer { fixture.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let oldMenu = fixture.menu()
        let before = fixture.harness.pasteboard.changeCount
        model.selectedItemId = login.id
        let approved = try await fixture.verify()
        try #require(approved)
        model.mainWindowClosed()
        #expect(!model.isRevealed(login, store: store))
        await fixture.show(login.id)
        let target = try #require(fixture.quick.commandTarget(in: store))
        #expect(fixture.quick.perform(command, target: target, store: store))
        #expect(fixture.windows == 1)
        let waiting = try #require(model.presentation.handoff)
        fixture.focused = true
        let state = VaultMenuState()
        fixture.menu(state).finishHandoff(waiting)
        #expect(model.presentation.handoff == waiting)
        let epoch = store.sessionEpoch
        let gate = TrashMoveGate()
        defer { gate.open() }
        fixture.harness.engine.sessionTransitionGate = gate
        let bootstrap = Task { await model.bootstrapMainWindow(in: store) }
        try await gate.waitUntilEntered()
        #expect(store.sessionEpoch != epoch)
        oldMenu.finishHandoff(waiting)
        gate.open()
        await bootstrap.value
        let reopened = fixture.menu(state)
        reopened.finishHandoff(waiting)
        #expect(model.presentation.handoff == nil)
        #expect(model.presentedEditorMode == nil)
        #expect(!model.isGeneratorPresented)
        #expect(fixture.opened.isEmpty)
        #expect(!model.isRevealed(login, store: store))
        #expect(!fixture.quick.perform(command, target: target, store: store))
        await fixture.show(login.id)
        let fresh = try #require(fixture.quick.commandTarget(in: store))
        #expect(fixture.quick.perform(command, target: fresh, store: store))
        fixture.focused = true
        let request = try #require(model.presentation.handoff)
        reopened.finishHandoff(request)
        switch command {
        case .edit, .website:
            let prompt = try #require(model.presentation.handoff)
            #expect(prompt.requiresVerification)
            let verified = try await fixture.verify()
            try #require(verified)
            reopened.finishHandoff(prompt, verified: verified)
            #expect((model.presentedEditorMode != nil) == (command == .edit))
            #expect(fixture.opened.count == (command == .website ? 1 : 0))
        case .openInMainWindow:
            #expect(model.selectedItemId == login.id)
            #expect(!model.isRevealed(login, store: store))
        case .create:
            #expect(model.presentedEditorMode?.draft.isEditing == false)
        case .generator:
            #expect(model.isGeneratorPresented)
        }
        #expect(model.presentation.handoff == nil)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }

    @Test(arguments: [false, true])
    func lockedAndSignedOutPanelsOnlyOpenTheMainWindow(_ signedOut: Bool) async throws {
        let fixture = try await Fixture([TestFixtures.login(id: "one", name: "One")])
        defer { fixture.cleanup() }
        if signedOut {
            try await fixture.store.signOut()
        } else {
            fixture.store.isBiometricUnlockEnabled = false
            try await fixture.store.lock()
        }
        let before = fixture.harness.pasteboard.changeCount
        await fixture.show()
        let open = try key(kVK_ANSI_O, "o")
        #expect(!fixture.send(open))
        #expect(fixture.windows == 0)
        let transfer = try key(kVK_Return, "\r", .shift)
        #expect(fixture.send(transfer))
        #expect(!fixture.send(transfer))
        #expect(fixture.windows == 1)
        #expect(fixture.model.presentation.handoff == nil)
        #expect(fixture.model.selectedItemId == nil)
        #expect(fixture.opened.isEmpty)
        #expect(fixture.harness.pasteboard.changeCount == before)
    }
}
