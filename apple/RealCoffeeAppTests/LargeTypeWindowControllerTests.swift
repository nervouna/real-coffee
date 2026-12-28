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
    func theVaultMenuActionFollowsTheSelectedItemsPasswordAndTheLockState() async throws {
        let harness = try await Self.signedInHarness(items: [
            TestFixtures.login(id: "login", name: "Bank", password: "bank-password-123"),
            TestFixtures.login(id: "bare", name: "Bare", password: nil),
        ])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()

        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        viewModel.selectedItemId = "bare"
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        viewModel.selectedItemId = "login"
        #expect(viewModel.canShowSelectedPasswordInLargeType(store: store))

        viewModel.showSelectedPasswordInLargeType(store: store)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "Password", value: "bank-password-123"))

        try await store.lock()
        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
    }

    @Test
    @MainActor
    func theVaultMenuActionIsDisabledUntilARepromptItemIsVerified() async throws {
        var item = TestFixtures.login(id: "login", name: "Bank", password: "bank-password-123")
        item.reprompt = 1
        let harness = try await Self.signedInHarness(items: [item])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"

        #expect(!viewModel.canShowSelectedPasswordInLargeType(store: store))
        viewModel.showSelectedPasswordInLargeType(store: store)
        #expect(viewModel.presentedLargeType(store: store) == nil)

        viewModel.repromptPassword = Self.masterPassword
        _ = await viewModel.submitRepromptPassword(for: try #require(store.items.first), store: store)
        #expect(viewModel.canShowSelectedPasswordInLargeType(store: store))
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
