import AppKit
import Carbon
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@Suite(.serialized)
@MainActor
struct LargeTypePanelTests {
    @MainActor
    private final class Clock {
        var seconds: UInt64 = 59
    }

    private func signedIn(_ items: [FfiVaultItem]) async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = items
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "test@example.com",
            masterPassword: harness.engine.expectedMasterPassword
        )
        return harness
    }

    private func makeController(
        _ model: VaultSplitViewModel,
        _ store: VaultStore,
        clock: Clock? = nil
    ) -> LargeTypeWindowController {
        LargeTypeWindowController(store: store, viewModel: model, now: { clock?.seconds ?? 59 }) { panel in
            panel.contentView?.layoutSubtreeIfNeeded()
        }
    }

    private func key(
        _ code: Int,
        in panel: LargeTypePanel,
        modifiers: NSEvent.ModifierFlags = [],
        characters: String = "",
        windowNumber: Int? = nil
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: windowNumber ?? panel.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: UInt16(code)
        ))
    }

    private func buttons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap { buttons(in: $0) }
    }

    private func controls(in panel: LargeTypePanel, expected: Int) async throws -> [NSButton] {
        let root = try #require(panel.contentView as? NSHostingView<LargeTypeView>)
        let deadline = ContinuousClock.now + .seconds(3)
        while true {
            root.layoutSubtreeIfNeeded()
            let controls = buttons(in: root)
            if controls.count >= expected || ContinuousClock.now >= deadline {
                return controls
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test
    func arrowsCycleAnAuthorizedLoginAndCopyAFreshUnformattedCode() async throws {
        let login = TestFixtures.login(id: "login", name: "Login", totp: "JBSWY3DPEHPK3PXP")
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        model.showSelectedItemInLargeType(store: store)
        let clock = Clock()
        let controller = makeController(model, store, clock: clock)
        let panel = try #require(controller.panel)
        defer { controller.panel?.cancelOperation(nil) }
        let initial = try #require(model.largeTypePage(store: store))
        let frame = panel.frame
        let clipboard = harness.pasteboard.changeCount
        #expect(initial.index == 1)
        #expect(initial.count == 3)
        #expect(panel.sharingType == .none)
        let next = try key(kVK_RightArrow, in: panel, modifiers: [.function, .numericPad])
        #expect(panel.route(next) == nil)
        let page = try #require(model.largeTypePage(store: store))
        #expect(page.isTotp)
        #expect(page.presentationId == initial.presentationId)
        let before = try #require(model.largeTypeContent(on: page, store: store, timestampSecs: clock.seconds))
        let titled = before.title == login.name
        #expect(titled)
        #expect(before.field.label == "TOTP Code")
        #expect(before.remainingSeconds == 1)
        let grid = LargeTypeGrid(value: before.field.value, isTotp: true, width: frame.width)
        #expect(grid.breakAfter == 3)
        #expect(grid.layout.rows.flatMap { $0.map(\.position) } == [1, 2, 3, 4, 5, 6])
        #expect(harness.pasteboard.changeCount == clipboard)
        clock.seconds = 60
        let copy = try key(kVK_ANSI_C, in: panel, modifiers: [.command], characters: "c")
        #expect(panel.route(copy) == nil)
        let after = try #require(model.largeTypeContent(on: page, store: store, timestampSecs: clock.seconds))
        let current = try #require(try store.totpCode(for: login, timestampSecs: clock.seconds))
        let fresh = before.field.value != after.field.value && after.field.value == current.code
        let copied = harness.pasteboard.string(forType: .string) == current.code
        #expect(fresh)
        #expect(copied)
        #expect(after.remainingSeconds == 30)
        #expect(harness.pasteboard.types?.contains(.concealed) == true)
        let copiedAt = harness.pasteboard.changeCount
        for (code, index) in [(kVK_DownArrow, 0), (kVK_LeftArrow, 2), (kVK_UpArrow, 1)] {
            let arrow = try key(code, in: panel)
            #expect(panel.route(arrow) == nil)
            #expect(model.largeTypePage(store: store)?.index == index)
            #expect(model.selectedItemId == login.id)
            #expect(controller.panel === panel)
            #expect(panel.frame == frame)
        }
        #expect(harness.pasteboard.changeCount == copiedAt)
        #expect(!model.copyLargeType(on: initial, store: store, timestampSecs: 60))
        #expect(!model.cycleLargeType(from: page, forward: true, store: store))
        #expect(harness.pasteboard.changeCount == copiedAt)
    }

    @Test
    func nativeControlsCycleCardFieldsInPlaceAndReopeningStartsAtNumber() async throws {
        let card = TestFixtures.card(id: "card", name: "Card")
        let harness = try await signedIn([card])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = card.id
        let store = harness.store
        model.showSelectedItemInLargeType(store: store)
        let controller = makeController(model, store)
        let panel = try #require(controller.panel)
        defer { controller.panel?.cancelOperation(nil) }
        let frame = panel.frame
        let before = harness.pasteboard.changeCount
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        #expect(abs(frame.midX - visible.midX) <= 1)
        #expect(abs(frame.midY - visible.midY) <= 1)
        let arrows = try await controls(in: panel, expected: 2)
        let previous = try #require(arrows.first { $0.accessibilityLabel() == "Previous field" })
        let next = try #require(arrows.first { $0.accessibilityLabel() == "Next field" })
        #expect(previous.isEnabled)
        #expect(next.isEnabled)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .cardNumber)
        next.performClick(nil)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .expiration)
        let expiry = try #require(model.largeTypePage(store: store))
        #expect(expiry.index == 2)
        #expect(expiry.count == 4)
        #expect(harness.pasteboard.changeCount == before)
        #expect(model.copyLargeType(on: expiry, store: store, timestampSecs: 59))
        let copied = harness.pasteboard.string(forType: .string) == "12 / 2029"
        #expect(copied)
        let copiedAt = harness.pasteboard.changeCount
        let arrow = try key(kVK_RightArrow, in: panel)
        #expect(panel.route(arrow) == nil)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .securityCode)
        await Task.yield()
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.panel === panel)
        #expect(panel.sharingType == .none)
        #expect(panel.frame == frame)
        #expect(model.selectedItemId == card.id)
        #expect(harness.pasteboard.changeCount == copiedAt)
        let esc = try key(kVK_Escape, in: panel)
        #expect(panel.route(esc) == nil)
        #expect(panel.contentView == nil)
        #expect(controller.panel == nil)
        #expect(model.largeTypePresentationId == nil)
        model.showSelectedItemInLargeType(store: store)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .cardNumber)
        previous.performClick(nil)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .cardNumber)
        model.dismissLargeType()
    }

    @Test
    func previousButtonWrapsFromTheFirstOfTwoIdenticallyNamedHiddenFields() async throws {
        let fields = ["first", "second"].map {
            FfiVaultField(name: "PIN", fieldType: .hidden, value: $0, linkedId: nil)
        }
        let note = TestFixtures.secureNote(id: "note", name: "Note", notes: nil, fields: fields)
        let harness = try await signedIn([note])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = note.id
        model.showSelectedItemInLargeType(store: store)
        let controller = makeController(model, store)
        defer { controller.panel?.cancelOperation(nil) }
        let panel = try #require(controller.panel)
        let arrows = try await controls(in: panel, expected: 2)
        let previous = try #require(arrows.first { $0.accessibilityLabel() == "Previous field" })
        let before = harness.pasteboard.changeCount
        previous.performClick(nil)
        let page = try #require(model.largeTypePage(store: store))
        #expect(page.index == 1)
        #expect(harness.pasteboard.changeCount == before)
        #expect(model.copyLargeType(on: page, store: store, timestampSecs: 59))
        let copied = harness.pasteboard.string(forType: .string) == fields[1].value
        #expect(copied)
    }

    @Test
    func directHiddenFieldUsesConcealedTimeoutWithoutMovingTheSelection() async throws {
        let hidden = FfiVaultField(name: "PIN", fieldType: .hidden, value: "example", linkedId: nil)
        let login = TestFixtures.login(id: "login", name: "Login", fields: [hidden])
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        store.clipboardClearTimeoutSeconds = 0.1
        model.selectedItemId = login.id
        let action = try #require(VaultDetailAccess(store: store, model: model, id: login.id)?.largeTypeAction("field-0"))
        action()
        let controller = makeController(model, store)
        let panel = try #require(controller.panel)
        let page = try #require(model.largeTypePage(store: store))
        #expect(page.index == 2)
        defer { controller.panel?.cancelOperation(nil) }
        let copy = try key(kVK_ANSI_C, in: panel, modifiers: [.command], characters: "c")
        #expect(panel.route(copy) == nil)
        let copied = harness.pasteboard.string(forType: .string) == hidden.value
        #expect(copied)
        #expect(harness.pasteboard.types?.contains(.concealed) == true)
        #expect(model.selectedItemId == login.id)
        panel.cancelOperation(nil)
        let deadline = ContinuousClock.now + .seconds(3)
        while harness.pasteboard.string(forType: .string) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let expired = harness.pasteboard.string(forType: .string) == nil
        #expect(expired)
    }

    @Test
    func oneFieldHidesTheNavigationAndDoesNotConsumeUnrelatedCommands() async throws {
        let login = TestFixtures.login(id: "only", name: "Only", username: nil)
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = login.id
        model.showSelectedItemInLargeType(store: store)
        let controller = makeController(model, store)
        let panel = try #require(controller.panel)
        defer { controller.panel?.cancelOperation(nil) }
        let buttons = try await controls(in: panel, expected: 0)
        let navigation = buttons.compactMap { $0.accessibilityLabel() }
        #expect(!navigation.contains("Next field"))
        #expect(!navigation.contains("Previous field"))
        let page = try #require(model.largeTypePage(store: store))
        #expect(page.count == 1)
        let arrow = try key(kVK_LeftArrow, in: panel)
        #expect(panel.route(arrow) == nil)
        #expect(model.largeTypePage(store: store) == page)
        let pasteboard = harness.pasteboard.changeCount
        let foreign = try key(kVK_ANSI_C, in: panel, modifiers: [.command], characters: "c", windowNumber: 0)
        #expect(panel.route(foreign) === foreign)
        let modified = try key(kVK_ANSI_C, in: panel, modifiers: [.command, .shift], characters: "C")
        #expect(panel.route(modified) === modified)
        let edit = try key(kVK_LeftArrow, in: panel, modifiers: [.option])
        #expect(panel.route(edit) === edit)
        #expect(harness.pasteboard.changeCount == pasteboard)
    }

    @Test
    func outsideClickAndLosingFocusImmediatelyRetireThePresentation() async throws {
        let login = TestFixtures.login(id: "login", name: "Login")
        let harness = try await signedIn([login])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let store = harness.store
        for reason in ["outside", "resign", "close"] {
            model.showSelectedItemInLargeType(store: store)
            let controller = makeController(model, store)
            let panel = try #require(controller.panel)
            let current = try #require(model.largeTypePage(store: store))
            let pasteboard = harness.pasteboard.changeCount
            if reason == "outside" {
                let click = try #require(NSEvent.mouseEvent(
                    with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                ))
                #expect(panel.route(click) === click)
            } else if reason == "resign" {
                NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
            } else {
                panel.close()
            }
            #expect(controller.panel == nil)
            #expect(panel.contentView == nil)
            #expect(model.largeTypePresentationId == nil)
            #expect(!model.copyLargeType(on: current, store: store, timestampSecs: 59))
            #expect(harness.pasteboard.changeCount == pasteboard)
        }
    }

    @Test(arguments: ["switch", "end", "metadata", "replace", "lock", "signOut", "reopen"])
    func obsoleteControlsCannotCopyCycleOrResolveAReplacement(_ change: String) async throws {
        var item = TestFixtures.login(id: "protected", name: "Protected")
        item.reprompt = 1
        let harness = try await signedIn([item, TestFixtures.card(id: "other", name: "Other")])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        #expect(approved)
        model.showSelectedItemInLargeType(store: store)
        let controller = makeController(model, store)
        let panel = try #require(controller.panel)
        defer { controller.panel?.cancelOperation(nil) }
        let current = try #require(model.largeTypePage(store: store))
        let copy = try key(kVK_ANSI_C, in: panel, modifiers: [.command], characters: "c")
        let arrow = try key(kVK_DownArrow, in: panel)
        switch change {
        case "switch":
            model.selectedItemId = "other"
            model.selectedItemId = item.id
        case "end":
            model.endDetailReveal()
        case "metadata":
            harness.engine.storedItems[0].favorite.toggle()
            try store.reloadItemsFromSharedStorage()
            #expect(model.canShowSelectedItemInLargeType(store: store))
        case "replace":
            harness.engine.storedItems[0].login?.password = "replacement"
            try store.reloadItemsFromSharedStorage()
        case "lock":
            try await store.lock()
        case "signOut":
            try await store.signOut()
        default:
            model.dismissLargeType()
        }
        let before = harness.pasteboard.changeCount
        let expired = model.largeTypeContent(on: current, store: store, timestampSecs: 59) == nil
        #expect(expired)
        #expect(!model.copyLargeType(on: current, store: store, timestampSecs: 59))
        #expect(!model.cycleLargeType(from: current, forward: true, store: store))
        if store.status == .unlocked {
            if !model.canShowSelectedItemInLargeType(store: store) {
                let latest = try #require(store.publishedItem(for: item.id))
                model.repromptPassword = harness.engine.expectedMasterPassword
                let fresh = await model.submitRepromptPassword(for: latest, store: store)
                #expect(fresh)
            }
            model.showSelectedItemInLargeType(store: store)
            let reopened = try #require(model.largeTypePage(store: store))
            #expect(reopened.presentationId != current.presentationId)
        }
        let replacement = model.largeTypePage(store: store)
        #expect(!model.copyLargeType(on: current, store: store, timestampSecs: 59))
        #expect(!model.cycleLargeType(from: current, forward: false, store: store))
        _ = panel.route(arrow)
        _ = panel.route(copy)
        panel.cancelOperation(nil)
        #expect(model.largeTypePage(store: store) == replacement)
        #expect(harness.pasteboard.changeCount == before)
        model.dismissLargeType()
    }

    @Test
    func groupedCodesPreserveIndicesAndLongValuesRemainScrollable() {
        let code = LargeTypeGrid(value: "12345678", isTotp: true, width: 740)
        #expect(code.breakAfter == 4)
        #expect(code.layout.rows.flatMap { $0.map(\.position) } == Array(1...8))
        let plain = LargeTypeGrid(value: "12345678", isTotp: false, width: 740)
        #expect(plain.breakAfter == nil)
        let narrow = LargeTypeGrid(value: "12345678", isTotp: true, width: 360)
        #expect(narrow.layout.rows.map(\.count) == [4, 4])
        let grid = LargeTypeGrid(value: String(repeating: "x", count: 128), isTotp: false, width: 720)
        #expect(grid.layout.rows.count > 2)
        #expect(grid.layout.rows.last?.last?.position == 128)
        let longSize = LargeTypeMetrics.panelSize(
            layout: grid.layout, availableWidth: 720, availableHeight: 480, multipleFields: true
        )
        let codeSize = LargeTypeMetrics.panelSize(
            layout: code.layout, availableWidth: 720, availableHeight: 480, multipleFields: true, grouped: true
        )
        #expect(longSize == codeSize)
        #expect(longSize.width <= 720)
        #expect(longSize.height <= 480)
    }
}
