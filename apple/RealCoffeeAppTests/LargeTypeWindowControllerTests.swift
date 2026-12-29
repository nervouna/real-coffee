import AppKit
import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct LargeTypeWindowControllerTests {
    private static let masterPassword = "MasterPassword!2026"

    @MainActor
    private static func signedInHarness(items: [FfiVaultItem]) async throws -> TestStoreHarness {
        let harness = TestStoreHarness.make()
        harness.engine.storedItems = items
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: masterPassword
        )
        return harness
    }

    @MainActor
    private static func settle(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private struct Fixture {
        let harness: TestStoreHarness
        let viewModel: VaultSplitViewModel
        let controller: LargeTypeWindowController

        func present() throws {
            let item = try #require(harness.store.items.first(where: { $0.id == "login" }))
            let field = try #require(viewModel.largeTypeFields(of: item).first)
            viewModel.showInLargeType(field, of: item, store: harness.store)
        }
    }

    @MainActor
    private static func fixture(
        items: [FfiVaultItem] = [TestFixtures.login(id: "login", name: "Bank", password: "bank-password-123")]
    ) async throws -> Fixture {
        let harness = try await signedInHarness(items: items)
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let controller = LargeTypeWindowController(store: harness.store, viewModel: viewModel)
        return Fixture(harness: harness, viewModel: viewModel, controller: controller)
    }

    @Test
    @MainActor
    func detailMenuLeavesPrimaryClicksAndSelectionDragsAlone() {
        let target = LargeTypeRowMenu.Target.self
        #expect(target.accepts(.rightMouseDown, modifiers: []))
        #expect(target.accepts(.leftMouseDown, modifiers: .control))
        #expect(!target.accepts(.leftMouseDown, modifiers: []))
        #expect(!target.accepts(.leftMouseDown, modifiers: .shift))
        #expect(!target.accepts(.leftMouseDown, modifiers: .command))
        #expect(!target.accepts(.leftMouseDragged, modifiers: []))
        #expect(!target.accepts(.keyDown, modifiers: .command))
        #expect(!target.accepts(.scrollWheel, modifiers: []))
    }

    @MainActor
    private static func passwordMenu(
        _ target: LargeTypeRowMenu.Target, model: VaultSplitViewModel, store: VaultStore
    ) throws -> NSMenu {
        let access = try #require(VaultDetailAccess(store: store, model: model, id: "login"))
        let command = try #require(LargeTypeRowMenu("password", access: access))
        target.command = command
        return try target.menuForSecondaryClick()
    }

    @MainActor
    private static func authorize(_ model: VaultSplitViewModel, store: VaultStore, biometric: Bool) async throws {
        let item = try #require(model.selectedItem(in: store))
        let verified: Bool
        if biometric {
            await settle { store.canVerifyWithBiometrics }
            try #require(store.canVerifyWithBiometrics)
            verified = await model.submitRepromptBiometrics(for: item, store: store)
        } else {
            model.repromptPassword = masterPassword
            verified = await model.submitRepromptPassword(for: item, store: store)
        }
        try #require(verified)
    }

    @Test
    @MainActor
    func choosingTheDetailMenuCommandOpensThePasswordPanelAndEscapeDismissesIt() async throws {
        let fixture = try await Self.fixture()
        defer { fixture.harness.cleanup() }
        let store = fixture.harness.store
        let model = fixture.viewModel
        let item = try #require(model.selectedItem(in: store))
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        #expect(LargeTypeRowMenu("username", access: access) == nil)
        let target = LargeTypeRowMenu.Target()
        defer { target.command = nil }
        let menu = try Self.passwordMenu(target, model: model, store: store)
        #expect(menu.items.map(\.title) == ["Show in Large Type"])
        #expect(menu.items.allSatisfy { $0.keyEquivalent.isEmpty })
        menu.performActionForItem(at: 0)
        await Self.settle { fixture.controller.panel != nil }
        let panel = try #require(fixture.controller.panel)
        let presented = model.presentedLargeType(store: store)
        #expect(presented?.label == "Password")
        let matches = presented?.value == item.login?.password
        #expect(matches)
        panel.cancelOperation(nil)
        await Self.settle { fixture.controller.panel == nil }
        #expect(fixture.controller.panel == nil)
        #expect(model.presentedLargeType(store: store) == nil)
    }

    @Test(arguments: [false, true])
    @MainActor
    func anOpenDetailMenuCannotFollowSelectionOrSurviveReauthorization(_ biometric: Bool) async throws {
        var guarded = TestFixtures.login(id: "login", name: "Bank", password: "synthetic")
        guarded.reprompt = 1
        let harness = try await Self.signedInHarness(items: [guarded, TestFixtures.login(id: "other", name: "Other")])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = guarded.id
        let locked = try #require(VaultDetailAccess(store: store, model: model, id: guarded.id))
        #expect(LargeTypeRowMenu("password", access: locked) == nil)
        try await Self.authorize(model, store: store, biometric: biometric)
        let target = LargeTypeRowMenu.Target()
        defer { target.command = nil }
        let menu = try Self.passwordMenu(target, model: model, store: store)
        model.selectedItemId = "other"
        menu.performActionForItem(at: 0)
        #expect(model.selectedItemId == "other")
        #expect(model.presentedLargeType(store: store) == nil)
        model.selectedItemId = guarded.id
        try await Self.authorize(model, store: store, biometric: biometric)
        let beforeLock = try Self.passwordMenu(target, model: model, store: store)
        menu.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store) == nil)
        try await store.lock()
        beforeLock.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        try await store.unlockWithPassword(Self.masterPassword)
        try await Self.authorize(model, store: store, biometric: biometric)
        let current = try Self.passwordMenu(target, model: model, store: store)
        beforeLock.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store) == nil)
        current.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store)?.label == "Password")
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func detailMenuActionsRequireTheOriginalItemVersion(_ biometric: Bool, hasRevision: Bool) async throws {
        var guarded = TestFixtures.login(id: "login", name: "Bank")
        guarded.reprompt = 1
        if hasRevision {
            guarded.revisionDate = "2026-12-27T00:00:00Z"
        }
        let harness = try await Self.signedInHarness(items: [guarded, TestFixtures.login(id: "other", name: "Other")])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = guarded.id
        try await Self.authorize(model, store: store, biometric: biometric)
        let target = LargeTypeRowMenu.Target()
        defer { target.command = nil }
        let original = try Self.passwordMenu(target, model: model, store: store)
        harness.engine.storedItems[1].name = "Unrelated"
        _ = try await store.sync()
        original.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store)?.label == "Password")
        model.dismissLargeType()

        harness.engine.storedItems[0].favorite.toggle()
        _ = try await store.sync()
        let favorite = try Self.passwordMenu(target, model: model, store: store)
        original.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)

        harness.engine.storedItems[0].folderId = "folder"
        try store.reloadItemsFromSharedStorage()
        let moved = try Self.passwordMenu(target, model: model, store: store)
        favorite.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)

        harness.engine.storedItems[0].login?.password = UUID().uuidString
        _ = try await store.sync()
        #expect(!model.canShowSelectedPasswordInLargeType(store: store))
        try await Self.authorize(model, store: store, biometric: biometric)
        let current = try Self.passwordMenu(target, model: model, store: store)
        moved.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        current.performActionForItem(at: 0)
        let shown = model.presentedLargeType(store: store)?.value
        let matches = shown != nil && shown == harness.engine.storedItems[0].login?.password
        #expect(matches)
    }

    @Test
    @MainActor
    func detailMenuActionsCannotSwitchStoresAtTheSameSessionEpoch() async throws {
        let login = TestFixtures.login(id: "login", name: "Bank")
        let first = try await Self.signedInHarness(items: [login])
        defer { first.cleanup() }
        let second = try await Self.signedInHarness(items: [login])
        defer { second.cleanup() }
        #expect(first.store.sessionEpoch == second.store.sessionEpoch)
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let target = LargeTypeRowMenu.Target()
        defer { target.command = nil }
        let original = try Self.passwordMenu(target, model: model, store: first.store)
        let alternate = try Self.passwordMenu(target, model: model, store: second.store)
        original.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        let returned = try Self.passwordMenu(target, model: model, store: first.store)
        alternate.performActionForItem(at: 0)
        original.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        returned.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: first.store)?.label == "Password")
    }

    @Test
    @MainActor
    func presentingAValueOpensABorderlessPanelHiddenFromScreenCapture() async throws {
        let fixture = try await Self.fixture()
        defer { fixture.harness.cleanup() }
        #expect(fixture.controller.panel == nil)

        try fixture.present()
        await Self.settle { fixture.controller.panel != nil }

        let panel = try #require(fixture.controller.panel)
        #expect(panel.sharingType == .none)
        #expect(panel.styleMask == [.borderless])
        #expect(panel.contentView != nil)
    }

    @Test
    @MainActor
    func lockingTheVaultClosesThePanel() async throws {
        let fixture = try await Self.fixture()
        defer { fixture.harness.cleanup() }
        try fixture.present()
        await Self.settle { fixture.controller.panel != nil }
        let panel = try #require(fixture.controller.panel)

        try await fixture.harness.store.lock()
        await Self.settle { fixture.controller.panel == nil }

        #expect(fixture.controller.panel == nil)
        #expect(!panel.isVisible)
        #expect(panel.contentView == nil)
    }

    @Test
    @MainActor
    func clearingThePresentedValueClosesThePanel() async throws {
        let fixture = try await Self.fixture()
        defer { fixture.harness.cleanup() }
        try fixture.present()
        await Self.settle { fixture.controller.panel != nil }
        #expect(fixture.controller.panel != nil)

        fixture.viewModel.dismissLargeType()
        await Self.settle { fixture.controller.panel == nil }

        #expect(fixture.controller.panel == nil)
    }

    @Test
    @MainActor
    func escapeAndResigningKeyDismissThePresentedValue() async throws {
        let fixture = try await Self.fixture()
        defer { fixture.harness.cleanup() }
        try fixture.present()
        await Self.settle { fixture.controller.panel != nil }
        let escaped = try #require(fixture.controller.panel)
        escaped.cancelOperation(nil)
        #expect(fixture.viewModel.presentedLargeType(store: fixture.harness.store) == nil)
        await Self.settle { fixture.controller.panel == nil }

        try fixture.present()
        await Self.settle { fixture.controller.panel != nil }
        let resigned = try #require(fixture.controller.panel)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: resigned)
        await Self.settle { fixture.viewModel.presentedLargeType(store: fixture.harness.store) == nil }
        #expect(fixture.viewModel.presentedLargeType(store: fixture.harness.store) == nil)
    }

    @Test
    @MainActor
    func theItemMenuUsesTheFirstEligibleFieldWhenThereIsNoPasswordAndExpiresOnLock() async throws {
        let harness = try await Self.signedInHarness(items: [
            TestFixtures.login(id: "login", name: "Bank", password: "bank-password-123"),
            TestFixtures.login(id: "bare", name: "Bare", password: nil),
        ])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()

        let menu = VaultMenuContext(store: store, model: viewModel, state: VaultMenuState()) { true }
        #expect(menu.target(id: viewModel.selectedItemId) == nil)
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        viewModel.selectedItemId = "bare"
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        let fallback = try #require(menu.target(id: "bare"))
        #expect(fallback.permits(.largeType))
        #expect(!fallback.permits(.reveal))
        viewModel.selectedItemId = "login"
        #expect(viewModel.canShowSelectedPasswordInLargeType(store: store))
        let login = try #require(menu.target(id: "login"))
        #expect(login.permits(.largeType))
        #expect(login.permits(.reveal))

        viewModel.showSelectedPasswordInLargeType(store: store)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "Password", value: "bank-password-123"))

        try await store.lock()
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        #expect(!menu.canUse(login))
        #expect(menu.target(id: login.id) == nil)
    }

    @Test
    @MainActor
    func theItemMenuActionsAreDisabledUntilARepromptItemIsVerified() async throws {
        var item = TestFixtures.login(id: "login", name: "Bank", password: "bank-password-123")
        item.reprompt = 1
        let harness = try await Self.signedInHarness(items: [item])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"

        let menu = VaultMenuContext(store: store, model: viewModel, state: VaultMenuState()) { true }
        let pending = try #require(menu.target(id: "login"))
        #expect(!pending.permits(.largeType))
        #expect(!pending.permits(.reveal))
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        viewModel.showSelectedPasswordInLargeType(store: store)
        #expect(viewModel.presentedLargeType(store: store) == nil)

        viewModel.repromptPassword = Self.masterPassword
        _ = await viewModel.submitRepromptPassword(for: try #require(store.items.first), store: store)
        #expect(viewModel.canShowSelectedPasswordInLargeType(store: store))
        #expect(!menu.canUse(pending))
        let approved = try #require(menu.target(id: "login"))
        #expect(approved.permits(.largeType))
        #expect(approved.permits(.reveal))
    }

    @Test
    @MainActor
    func anUpdatedTargetClosesThePanelAndExpiresItsMenuWithoutLosingMetadataApproval() async throws {
        var item = TestFixtures.login(id: "login", name: "Item")
        item.reprompt = 1
        let fixture = try await Self.fixture(items: [item])
        defer { fixture.harness.cleanup() }
        let model = fixture.viewModel
        let store = fixture.harness.store
        model.repromptPassword = Self.masterPassword
        let verified = await model.submitRepromptPassword(for: item, store: store)
        #expect(verified)
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let show = try #require(access.largeTypeAction("password"))
        show()
        await Self.settle { fixture.controller.panel != nil }
        let previous = try #require(fixture.controller.panel)
        fixture.harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        await Self.settle { fixture.controller.panel == nil }
        #expect(!previous.isVisible)
        #expect(previous.contentView == nil)
        #expect(model.canShowSelectedPasswordInLargeType(store: store))
        show()
        let absent = model.presentedLargeType(store: store) == nil
        #expect(absent)
    }

    @Test
    func theLongestPasswordKeepsThePanelWithinTheVisibleFrame() {
        let visible = CGSize(width: 1280, height: 800)
        let availableWidth = visible.width * 0.9
        let availableHeight = visible.height * 0.9
        let layout = LargeTypeLayout(
            value: String(repeating: "a", count: 128),
            maximumRowLength: LargeTypeMetrics.maximumRowLength(availableWidth: availableWidth)
        )

        let size = LargeTypeMetrics.panelSize(
            layout: layout,
            availableWidth: availableWidth,
            availableHeight: availableHeight
        )

        #expect(layout.rows.count > 1)
        #expect(size.height <= availableHeight)
        #expect(size.width <= availableWidth)
    }

    @Test
    func shortValuesKeepTheirNaturalHeight() {
        let layout = LargeTypeLayout(value: "abc123", maximumRowLength: 20)

        let size = LargeTypeMetrics.panelSize(layout: layout, availableWidth: 1152, availableHeight: 720)

        #expect(size.height == LargeTypeMetrics.headerHeight + LargeTypeMetrics.cellHeight + 2 * LargeTypeMetrics.padding)
    }
}
