import AppKit
import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

extension LargeTypeRowMenu.Target {
    func menuForSecondaryClick() throws -> NSMenu {
        let click = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        )
        let event = try #require(click)
        let opened = menu(for: event)
        return try #require(opened)
    }
}

@Suite
struct LargeTypeActionTests {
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

    private static func field(_ name: String, _ value: String, type: FfiFieldType) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: type, value: value, linkedId: nil)
    }

    private static func richLogin(id: String = "login", reprompt: UInt8? = nil) -> FfiVaultItem {
        var item = TestFixtures.login(
            id: id,
            name: "Bank",
            username: "bank-user",
            password: "bank-password-123",
            totp: "GEZDGNBVGY3TQOJQ",
            uri: "https://bank.example",
            notes: "bank-notes",
            fields: [
                field("Plain", "plain-value", type: .text),
                field("PIN", "9876", type: .hidden),
            ]
        )
        item.reprompt = reprompt
        return item
    }

    @MainActor
    private static func item(_ id: String, in store: VaultStore) throws -> FfiVaultItem {
        try #require(store.items.first(where: { $0.id == id }))
    }

    @MainActor
    private static func verify(_ item: FfiVaultItem, viewModel: VaultSplitViewModel, store: VaultStore) async {
        viewModel.repromptPassword = masterPassword
        _ = await viewModel.submitRepromptPassword(for: item, store: store)
    }

    @Test
    @MainActor
    func aLoginOffersItsPasswordTotpCodeAndHiddenFieldsOnly() {
        let viewModel = VaultSplitViewModel()
        let fields = viewModel.largeTypeFields(of: Self.richLogin())
        #expect(fields.map(\.label) == ["Password", "TOTP Code", "PIN"])
    }

    @Test
    @MainActor
    func aLoginWithoutPasswordOrTotpOffersNothingForThem() {
        let viewModel = VaultSplitViewModel()
        let bare = TestFixtures.login(id: "bare", name: "Bare", username: "u", password: nil, totp: nil)
        #expect(viewModel.largeTypeFields(of: bare).isEmpty)
    }

    @Test
    @MainActor
    func aCardOffersItsNumberAndSecurityCodeOnly() {
        let viewModel = VaultSplitViewModel()
        let fields = viewModel.largeTypeFields(of: TestFixtures.card(id: "card", name: "Visa"))
        #expect(fields.map(\.label) == ["Number", "Security Code"])
    }

    @Test
    @MainActor
    func anApiCredentialOffersItsSecretAndHiddenFieldsOnly() {
        let viewModel = VaultSplitViewModel()
        let item = TestFixtures.login(
            id: "api",
            name: "Stripe",
            username: "key-id",
            password: "sk_live_secret",
            totp: "GEZDGNBVGY3TQOJQ",
            uri: "https://api.stripe.com",
            fields: [
                Self.field("Real Coffee kind", "api-credential", type: .text),
                Self.field("Region", "eu", type: .text),
                Self.field("Signing", "whsec", type: .hidden),
            ],
            isApiCredential: true
        )
        #expect(viewModel.largeTypeFields(of: item).map(\.label) == ["Credential", "Signing"])
    }

    @Test
    @MainActor
    func noteIdentityAndSshItemsOfferNothing() {
        let viewModel = VaultSplitViewModel()
        #expect(viewModel.largeTypeFields(of: TestFixtures.secureNote(id: "n", name: "N", notes: "secret")).isEmpty)
        #expect(viewModel.largeTypeFields(of: TestFixtures.identity(id: "i", name: "I")).isEmpty)
        #expect(viewModel.largeTypeFields(of: TestFixtures.sshKey(id: "s", name: "S")).isEmpty)
    }

    @Test
    @MainActor
    func detailMenusUseTheSameEligibleFieldsAcrossItems() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.richLogin(),
            TestFixtures.card(id: "card", name: "Visa"),
            TestFixtures.login(id: "api", name: "API", isApiCredential: true),
        ])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        let cases = [
            ("login", "totp", "TOTP Code"),
            ("login", "field-1", "PIN"),
            ("card", "card-number", "Number"),
            ("card", "card-code", "Security Code"),
            ("api", "password", "Credential"),
        ]
        for (id, field, label) in cases {
            model.selectedItemId = id
            let access = try #require(VaultDetailAccess(store: store, model: model, id: id))
            let command = try #require(LargeTypeRowMenu(field, access: access))
            command.perform()
            #expect(model.presentedLargeType(store: store)?.label == label)
            model.dismissLargeType()
        }
    }

    @Test
    @MainActor
    func onlyTheStartingRowAdvertisesTheActiveLargeTypeShortcut() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.richLogin(),
            TestFixtures.card(id: "card", name: "Visa"),
            TestFixtures.login(id: "totp", name: "Code", username: nil, password: nil, totp: "JBSWY3DPEHPK3PXP"),
            TestFixtures.secureNote(id: "note", name: "Note", notes: nil, fields: [
                Self.field("Pin", "first", type: .hidden),
                Self.field("Pin", "second", type: .hidden),
            ]),
            TestFixtures.login(id: "api", name: "API", isApiCredential: true),
        ])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let menu = NSMenu()
        let section = menu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Item")
        submenu.autoenablesItems = false
        section.submenu = submenu
        let item = submenu.addItem(withTitle: "Show in Large Type", action: nil, keyEquivalent: "p")
        item.keyEquivalentModifierMask = [.command, .shift]
        item.isEnabled = true

        let cases = [
            ("login", ["password", "totp", "field-1"]),
            ("card", ["card-number", "card-code"]),
            ("totp", ["totp"]),
            ("note", ["field-0", "field-1"]),
            ("api", ["password"]),
        ]
        for (id, fields) in cases {
            model.selectedItemId = id
            let access = try #require(VaultDetailAccess(store: harness.store, model: model, id: id))
            for field in fields {
                let command = try #require(LargeTypeRowMenu(field, access: access))
                let expected = field == fields.first ? "Show in Large Type (⇧⌘P)" : "Show in Large Type"
                #expect(command.tooltip(in: menu) == expected)
            }
        }

        let access = try #require(VaultDetailAccess(store: harness.store, model: model, id: "api"))
        let credential = try #require(LargeTypeRowMenu("password", access: access))
        item.keyEquivalent = "l"
        item.keyEquivalentModifierMask = [.option, .command]
        #expect(credential.tooltip(in: menu) == "Show in Large Type")
        item.keyEquivalent = "k"
        item.keyEquivalentModifierMask = [.control, .option, .command]
        #expect(credential.tooltip(in: menu) == "Show in Large Type (⌃⌥⌘K)")
        item.isEnabled = false
        #expect(credential.tooltip(in: menu) == "Show in Large Type")
        item.isEnabled = true
        item.isHidden = true
        #expect(credential.tooltip(in: menu) == "Show in Large Type")
        item.isHidden = false
        item.keyEquivalent = ""
        #expect(credential.tooltip(in: menu) == "Show in Large Type")
        #expect(credential.tooltip(in: nil) == "Show in Large Type")
    }

    @Test
    @MainActor
    func inlineLargeTypeActionsRequireTheCurrentAuthorizedFieldAndNeverCopy() async throws {
        var login = Self.richLogin(reprompt: 1)
        login.fields.append(Self.field("Empty", "", type: .hidden))
        login.fields.append(Self.field("PIN", UUID().uuidString, type: .hidden))
        let harness = try await Self.signedInHarness(items: [login])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = login.id
        let access = try #require(VaultDetailAccess(store: store, model: model, id: login.id))
        let count = harness.pasteboard.changeCount
        #expect(LargeTypeRowMenu("password", access: access) == nil)
        await Self.verify(login, viewModel: model, store: store)
        for field in ["username", "notes", "field-0", "field-2"] {
            #expect(LargeTypeRowMenu(field, access: access) == nil)
        }
        let password = try #require(LargeTypeRowMenu("password", access: access))
        let totp = try #require(LargeTypeRowMenu("totp", access: access))
        let hidden = try #require(LargeTypeRowMenu("field-3", access: access))
        password.perform()
        #expect(model.presentedLargeType(store: store)?.label == "Password")
        model.dismissLargeType()
        totp.perform()
        #expect(model.presentedLargeType(store: store)?.label == "TOTP Code")
        model.dismissLargeType()
        hidden.perform()
        let exact = model.presentedLargeType(store: store)?.value == login.fields[3].value
        #expect(exact)
        model.dismissLargeType()
        harness.engine.storedItems[0].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        #expect(model.canShowSelectedPasswordInLargeType(store: store))
        password.perform()
        totp.perform()
        hidden.perform()
        #expect(model.largeTypePresentationId == nil)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test
    @MainActor
    func anOpenRowMenuKeepsItsOwnFieldUntilTheUnprotectedItemChanges() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin()])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = "login"
        let access = try #require(VaultDetailAccess(store: store, model: model, id: "login"))
        let target = LargeTypeRowMenu.Target()
        defer { target.command = nil }
        target.command = try #require(LargeTypeRowMenu("password", access: access))
        #expect(target.menu == nil)
        let passwordMenu = try target.menuForSecondaryClick()
        let passwordItem = try #require(passwordMenu.items.first)
        target.command = try #require(LargeTypeRowMenu("field-1", access: access))
        #expect(target.menu == nil)
        let hiddenMenu = try target.menuForSecondaryClick()
        #expect(hiddenMenu !== passwordMenu)
        #expect(passwordMenu.items.first === passwordItem)
        #expect(passwordItem.menu === passwordMenu)
        passwordMenu.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store)?.label == "Password")
        hiddenMenu.performActionForItem(at: 0)
        #expect(model.presentedLargeType(store: store)?.label == "PIN")
        model.dismissLargeType()

        harness.engine.storedItems[0].login?.password = UUID().uuidString
        _ = try await store.sync()
        #expect(LargeTypeRowMenu("password", access: access) == nil)
        passwordMenu.performActionForItem(at: 0)
        hiddenMenu.performActionForItem(at: 0)
        #expect(model.largeTypePresentationId == nil)
        let updated = try #require(VaultDetailAccess(store: store, model: model, id: "login"))
        let fresh = try #require(LargeTypeRowMenu("password", access: updated))
        fresh.perform()
        #expect(model.presentedLargeType(store: store)?.label == "Password")
        model.dismissLargeType()

        harness.engine.storedItems.removeAll()
        try store.reloadItemsFromSharedStorage()
        harness.engine.storedItems = [Self.richLogin()]
        try store.reloadItemsFromSharedStorage()
        passwordMenu.performActionForItem(at: 0)
        fresh.perform()
        #expect(model.largeTypePresentationId == nil)
        #expect(model.canShowSelectedPasswordInLargeType(store: store))
    }

    @Test
    @MainActor
    func aNonRepromptItemPresentsTheValueAtOnce() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin()])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let fields = viewModel.largeTypeFields(of: item)

        #expect(viewModel.presentedLargeType(store: store) == nil)
        viewModel.showInLargeType(fields[0], of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "Password", value: "bank-password-123"))

        viewModel.showInLargeType(fields[1], of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "TOTP Code", value: "263420"))

        viewModel.showInLargeType(fields[2], of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "PIN", value: "9876"))
    }

    @Test
    @MainActor
    func aRepromptItemPresentsNothingUntilVerified() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin(reprompt: 1)])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)

        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) == nil)

        await Self.verify(item, viewModel: viewModel, store: store)
        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) == LargeTypeValue(label: "Password", value: "bank-password-123"))
    }

    @Test
    @MainActor
    func askingForAnUnselectedRepromptItemSelectsItAndPresentsNothing() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.richLogin(reprompt: 1),
            TestFixtures.login(id: "other", name: "Other"),
        ])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "other"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)

        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.selectedItemId == "login")
        #expect(viewModel.presentedLargeType(store: store) == nil)
    }

    @Test
    @MainActor
    func lockingClearsAPresentedValue() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin()])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)
        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) != nil)

        try await store.lock()
        #expect(viewModel.presentedLargeType(store: store) == nil)
        try await store.unlockWithPassword(Self.masterPassword)
        #expect(viewModel.presentedLargeType(store: store) == nil)
    }

    @Test
    @MainActor
    func signingOutClearsAPresentedValue() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin()])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)
        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) != nil)

        try await store.signOut()
        #expect(viewModel.presentedLargeType(store: store) == nil)
    }

    @Test
    @MainActor
    func selectingAnotherItemClearsAPresentedValue() async throws {
        let harness = try await Self.signedInHarness(items: [
            Self.richLogin(),
            TestFixtures.login(id: "other", name: "Other"),
        ])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)
        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) != nil)

        viewModel.selectedItemId = "other"
        #expect(viewModel.presentedLargeType(store: store) == nil)
        viewModel.selectedItemId = "login"
        #expect(viewModel.presentedLargeType(store: store) == nil)
    }

    @Test
    @MainActor
    func dismissingClearsAPresentedValue() async throws {
        let harness = try await Self.signedInHarness(items: [Self.richLogin()])
        defer { harness.cleanup() }
        let store = harness.store
        let viewModel = VaultSplitViewModel()
        viewModel.selectedItemId = "login"
        let item = try Self.item("login", in: store)
        let password = try #require(viewModel.largeTypeFields(of: item).first)
        viewModel.showInLargeType(password, of: item, store: store, timestampSecs: 59)
        #expect(viewModel.presentedLargeType(store: store) != nil)

        viewModel.dismissLargeType()
        #expect(viewModel.presentedLargeType(store: store) == nil)
    }
}
