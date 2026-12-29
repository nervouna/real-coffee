import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@MainActor
@Suite
struct LargeTypeSelectionTests {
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

    private func hidden(_ name: String?, _ value: String?) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: .hidden, value: value, linkedId: nil)
    }

    @Test
    func loginOpensOnPasswordAndDirectCodeTracksTime() async throws {
        let item = TestFixtures.login(id: "login", name: "Login", totp: "JBSWY3DPEHPK3PXP")
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = item.id
        #expect(model.largeTypeField(id: "username", of: item) == nil)
        model.showSelectedItemInLargeType(store: store)
        let selection = try #require(model.activeLargeTypeSelection(store: store))
        #expect(selection.orderedFields.map(\.label) == ["Username", "Password", "TOTP Code"])
        #expect(selection.selectedIndex == 1)
        #expect(model.presentedLargeType(store: store)?.label == "Password")

        let code = try #require(model.largeTypeField(id: "totp", of: item))
        model.showInLargeType(code, of: item, store: store, timestampSecs: 59)
        #expect(model.activeLargeTypeSelection(store: store)?.selectedIndex == 2)
        let before = try #require(model.presentedLargeType(store: store))
        let after = try #require(model.presentedLargeType(store: store, timestampSecs: 60))
        let expected = try #require(try store.totpCode(for: item, timestampSecs: 60))
        let changed = before.value != after.value && after.value == expected.code
        #expect(changed)
        model.dismissLargeType()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        model.showSelectedItemInLargeType(store: store)
        #expect(model.activeLargeTypeSelection(store: store)?.selectedIndex == 1)
    }

    @Test
    func apiMetadataIsExcludedAndDuplicateHiddenLabelsKeepTheirPositions() async throws {
        let item = TestFixtures.login(
            id: "api", name: "API", totp: "JBSWY3DPEHPK3PXP",
            fields: [
                FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil),
                hidden("Signing", "first"),
                FfiVaultField(name: "Expires", fieldType: .text, value: "2029-01-01", linkedId: nil),
                hidden("Empty", ""),
                hidden("Signing", "second"),
            ],
            isApiCredential: true,
            apiCredentialExpiry: "2029-01-01"
        )
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = item.id
        model.showSelectedItemInLargeType(store: store)
        let selection = try #require(model.activeLargeTypeSelection(store: store))
        #expect(selection.orderedFields.map(\.label) == ["Key ID", "Credential", "Signing", "Signing"])
        #expect(selection.selectedIndex == 1)
        let row = try #require(model.largeTypeField(id: "field-2", of: item))
        model.showInLargeType(row, of: item, store: store)
        #expect(model.activeLargeTypeSelection(store: store)?.selectedIndex == 3)
        let matched = model.presentedLargeType(store: store)?.value == "second"
        #expect(matched)
    }

    @Test
    func cardAndIdentityKeepDetailFormattingAndSeparateInlineEligibility() async throws {
        var card = TestFixtures.card(id: "card", name: "Card")
        card.fields = [hidden("PIN", "sample")]
        let identity = TestFixtures.identity(id: "identity", name: "Identity")
        let harness = try await signedIn([card, identity])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = card.id
        model.showSelectedItemInLargeType(store: store)
        let selection = try #require(model.activeLargeTypeSelection(store: store))
        #expect(selection.orderedFields.map(\.label) == ["Cardholder", "Number", "Expiration", "Security Code", "PIN"])
        #expect(selection.selectedIndex == 1)
        #expect(model.largeTypeFields(of: card).map(\.id) == ["card-number", "card-code", "field-0"])
        model.showInLargeType(selection.orderedFields[2], of: card, store: store)
        let expiryMatches = model.presentedLargeType(store: store)?.value == "12 / 2029"
        #expect(expiryMatches)

        model.selectedItemId = identity.id
        model.showSelectedItemInLargeType(store: store)
        let documents = try #require(model.activeLargeTypeSelection(store: store))
        #expect(documents.orderedFields.map(\.label) == ["SSN", "Passport Number", "License Number"])
        #expect(documents.selectedIndex == 0)
        #expect(model.largeTypeFields(of: identity).isEmpty)
        for (field, value) in zip(documents.orderedFields, [
            identity.identity?.ssn, identity.identity?.passportNumber, identity.identity?.licenseNumber,
        ]) {
            model.showInLargeType(field, of: identity, store: store)
            let matches = model.presentedLargeType(store: store)?.value == value
            #expect(matches)
        }
    }

    @Test
    func missingPrimaryUsesFirstUsableFieldEvenWithoutAPassword() async throws {
        let login = TestFixtures.login(id: "login", name: "Login", password: nil, totp: "!")
        var card = TestFixtures.card(id: "card", name: "Card")
        card.card = FfiVaultCard(
            cardholderName: nil, brand: "Visa", number: "", expMonth: nil, expYear: "2029", code: nil
        )
        let harness = try await signedIn([login, card])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = login.id
        #expect(!model.canShowSelectedPasswordInLargeType(store: store))
        #expect(model.canShowSelectedItemInLargeType(store: store))
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        let loginTarget = try #require(menu.target(id: login.id))
        #expect(!loginTarget.permits(.reveal))
        #expect(loginTarget.permits(.largeType))
        menu.perform(.largeType, on: loginTarget)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .username)
        model.dismissLargeType()
        model.showSelectedItemInLargeType(store: store)
        #expect(model.activeLargeTypeSelection(store: store)?.orderedFields.map(\.label) == ["Username"])
        #expect(model.presentedLargeType(store: store)?.label == "Username")
        model.selectedItemId = card.id
        let cardTarget = try #require(menu.target(id: card.id))
        #expect(!cardTarget.permits(.reveal))
        menu.perform(.largeType, on: cardTarget)
        #expect(model.activeLargeTypeSelection(store: store)?.current == .expiration)
        model.dismissLargeType()
        model.showSelectedItemInLargeType(store: store)
        let expiryMatches = model.presentedLargeType(store: store) == LargeTypeValue(label: "Expiration", value: "2029")
        #expect(expiryMatches)
    }

    @Test
    func noHistoryNoteBodyOrSSHMaterialEntersTheSequence() async throws {
        var login = TestFixtures.login(id: "login", name: "Login", username: nil, password: nil, totp: "!")
        login.passwordHistory = [FfiVaultPasswordHistory(password: "previous", lastUsedDate: nil)]
        var ssh = TestFixtures.sshKey(id: "ssh", name: "SSH")
        ssh.fields = [hidden("Extra", "sample")]
        let plain = TestFixtures.secureNote(id: "plain", name: "Plain", notes: "body", fields: [hidden(nil, nil)])
        let note = TestFixtures.secureNote(
            id: "note", name: "Note", notes: "body", fields: [hidden(nil, "first"), hidden("Second", "value")]
        )
        let harness = try await signedIn([login, ssh, plain, note])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        for item in [login, ssh, plain] {
            model.selectedItemId = item.id
            #expect(!model.canShowSelectedItemInLargeType(store: store))
            model.showSelectedItemInLargeType(store: store)
            #expect(model.presentedLargeType(store: store)?.label == nil)
        }
        model.selectedItemId = note.id
        model.showSelectedItemInLargeType(store: store)
        #expect(model.activeLargeTypeSelection(store: store)?.orderedFields.map(\.label) == ["Field", "Second"])
        #expect(model.presentedLargeType(store: store)?.label == "Field")
    }

    @Test
    func changingSelectionAndInvalidatingRepromptRevokeResolution() async throws {
        var item = TestFixtures.login(id: "gated", name: "Gated")
        item.reprompt = 1
        let other = TestFixtures.login(id: "other", name: "Other")
        let harness = try await signedIn([item, other])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = item.id
        #expect(!model.canShowSelectedItemInLargeType(store: store))
        model.showSelectedItemInLargeType(store: store)
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: item, store: store)
        #expect(verified)
        model.showSelectedItemInLargeType(store: store)
        #expect(model.presentedLargeType(store: store)?.label != nil)
        model.endDetailReveal()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        #expect(model.presentedLargeType(store: store)?.label == nil)

        model.selectedItemId = other.id
        model.showSelectedItemInLargeType(store: store)
        let row = try #require(model.largeTypeField(id: "password", of: other))
        model.selectedItemId = item.id
        model.showInLargeType(row, of: other, store: store)
        #expect(model.selectedItemId == item.id)
        #expect(model.presentedLargeType(store: store)?.label == nil)
    }

    @Test
    func protectedItemsWithEqualIDsAndEpochsStillRequireTheirOwnStoreVerification() async throws {
        var item = TestFixtures.login(id: "gated", name: "Gated")
        item.reprompt = 1
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let peer = try await signedIn([item])
        defer { peer.cleanup() }
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        #expect(harness.store.sessionEpoch == peer.store.sessionEpoch)
        model.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: item, store: harness.store)
        #expect(verified)
        model.showSelectedItemInLargeType(store: harness.store)
        #expect(model.presentedLargeType(store: harness.store)?.label != nil)
        #expect(model.activeLargeTypeSelection(store: peer.store) == nil)
        #expect(!model.canShowSelectedItemInLargeType(store: peer.store))
        #expect(!model.canShowSelectedPasswordInLargeType(store: peer.store))
        model.dismissLargeType()
        model.showSelectedItemInLargeType(store: peer.store)
        #expect(model.presentedLargeType(store: peer.store)?.label == nil)
    }

    @Test
    func unrelatedRefreshPreservesTheExactPanelButMetadataExpiresItsActions() async throws {
        var item = TestFixtures.card(id: "target", name: "Card")
        item.reprompt = 1
        let harness = try await signedIn([item, TestFixtures.login(id: "other", name: "Other")])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        model.repromptPassword = harness.engine.expectedMasterPassword
        let verified = await model.submitRepromptPassword(for: item, store: store)
        #expect(verified)
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let show = try #require(access.largeTypeAction("card-code"))
        show()
        let panel = try #require(model.largeTypePresentationId)
        #expect(model.activeLargeTypeSelection(store: store)?.current.id == "card-code")
        harness.engine.storedItems[1].name = "Unrelated"
        harness.engine.storedItems.reverse()
        try store.reloadItemsFromSharedStorage()
        #expect(model.activeLargeTypeSelection(store: store)?.current.id == "card-code")
        #expect(model.presentedLargeType(store: store)?.label == "Security Code")
        #expect(model.largeTypePresentationId == panel)

        harness.engine.storedItems[1].favorite.toggle()
        harness.engine.storedItems[1].revisionDate = "2026-12-27T00:00:01Z"
        try store.reloadItemsFromSharedStorage()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        #expect(model.presentedLargeType(store: store)?.label == nil)
        #expect(model.canShowSelectedItemInLargeType(store: store))
        show()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        model.showSelectedItemInLargeType(store: store)
        let replacement = try #require(model.largeTypePresentationId)
        #expect(replacement != panel)
        show()
        #expect(model.largeTypePresentationId == replacement)
        #expect(model.activeLargeTypeSelection(store: store)?.current.id == "card-number")

        harness.engine.storedItems[1].folderId = "folder"
        try store.reloadItemsFromSharedStorage()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        #expect(model.canShowSelectedItemInLargeType(store: store))
    }

    @Test
    func aByteDifferentHiddenValueAndReversionCannotReviveAnEarlierMenu() async throws {
        var item = TestFixtures.secureNote(id: "note", name: "Note", notes: nil, fields: [hidden("PIN", "é")])
        item.reprompt = 1
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let store = harness.store
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        model.repromptPassword = harness.engine.expectedMasterPassword
        let approved = await model.submitRepromptPassword(for: item, store: store)
        #expect(approved)
        let access = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let show = try #require(access.largeTypeAction("field-0"))
        show()
        #expect(model.presentedLargeType(store: store)?.label == "PIN")
        harness.engine.storedItems[0].fields[0].value = "e\u{301}"
        try store.reloadItemsFromSharedStorage()
        #expect(model.activeLargeTypeSelection(store: store) == nil)
        #expect(!model.canShowSelectedItemInLargeType(store: store))
        harness.engine.storedItems[0] = item
        try store.reloadItemsFromSharedStorage()
        #expect(!model.canShowSelectedItemInLargeType(store: store))
        model.repromptPassword = harness.engine.expectedMasterPassword
        let reapproved = await model.submitRepromptPassword(for: item, store: store)
        #expect(reapproved)
        show()
        #expect(model.presentedLargeType(store: store)?.label == nil)
        let fresh = try #require(VaultDetailAccess(store: store, model: model, id: item.id))
        let reopen = try #require(fresh.largeTypeAction("field-0"))
        reopen()
        #expect(model.presentedLargeType(store: store)?.label == "PIN")
    }

    @Test
    func replacingASameIDItemCannotRetargetAnOpenFieldOrCode() async throws {
        var item = TestFixtures.login(id: "login", name: "Login", totp: "JBSWY3DPEHPK3PXP")
        item.fields = [hidden("Signing", "old")]
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = item.id
        let row = try #require(model.largeTypeField(id: "field-0", of: item))
        model.showInLargeType(row, of: item, store: store)
        #expect(model.presentedLargeType(store: store)?.label != nil)
        var replacement = item
        replacement.fields = [hidden("Signing", "replacement")]
        _ = try await store.updateItem(replacement)
        #expect(model.presentedLargeType(store: store)?.label == nil)
        model.showInLargeType(row, of: item, store: store)
        #expect(model.presentedLargeType(store: store)?.label == nil)
        let current = try #require(store.items.first)
        let code = try #require(model.largeTypeField(id: "totp", of: current))
        model.showInLargeType(code, of: current, store: store)
        #expect(model.presentedLargeType(store: store)?.label != nil)
        replacement.login?.totp = "GEZDGNBVGY3TQOJQ"
        _ = try await store.updateItem(replacement)
        #expect(model.presentedLargeType(store: store, timestampSecs: 60)?.label == nil)
    }

    @Test
    func removalLockAndAnotherStoreCannotResolveAnEarlierPresentation() async throws {
        let item = TestFixtures.login(id: "login", name: "Login")
        let harness = try await signedIn([item])
        defer { harness.cleanup() }
        let peer = try await signedIn([item])
        defer { peer.cleanup() }
        let model = VaultSplitViewModel()
        let store = harness.store
        model.selectedItemId = item.id
        model.showSelectedItemInLargeType(store: store)
        #expect(model.presentedLargeType(store: peer.store)?.label == nil)
        #expect(model.presentedLargeType(store: store)?.label != nil)
        model.showSelectedItemInLargeType(store: peer.store)
        try await harness.store.deleteItem(id: item.id)
        #expect(model.presentedLargeType(store: peer.store)?.label != nil)
        #expect(model.presentedLargeType(store: store)?.label == nil)
        try await peer.store.lock()
        #expect(model.presentedLargeType(store: peer.store)?.label == nil)
        try await peer.store.unlockWithPassword(peer.engine.expectedMasterPassword)
        #expect(model.presentedLargeType(store: peer.store)?.label == nil)
        model.showSelectedItemInLargeType(store: peer.store)
        #expect(model.presentedLargeType(store: peer.store)?.label != nil)
        try await peer.store.deleteItem(id: item.id)
        #expect(model.activeLargeTypeSelection(store: peer.store) == nil)
        #expect(model.presentedLargeType(store: peer.store)?.label == nil)
    }
}
