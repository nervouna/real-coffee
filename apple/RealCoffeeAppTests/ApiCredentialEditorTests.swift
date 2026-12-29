import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct ApiCredentialEditorTests {
    @MainActor
    private func signedIn(_ harness: TestStoreHarness) async throws {
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
    }

    private func existing(fields: [FfiVaultField], expiry: String?) -> FfiVaultItem {
        TestFixtures.login(
            id: "api-1",
            name: "AWS",
            username: "AKIA123",
            password: "secret-1",
            uri: "https://api.aws.example",
            notes: "rotate yearly",
            fields: fields,
            isApiCredential: true,
            apiCredentialExpiry: expiry
        )
    }

    private let marker = FfiVaultField(
        name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil
    )
    private let unknown = FfiVaultField(
        name: "Account ID", fieldType: .other(code: 9), value: "1234", linkedId: nil
    )

    private func expires(_ value: String) -> FfiVaultField {
        FfiVaultField(name: "Expires", fieldType: .text, value: value, linkedId: nil)
    }

    @Test
    @MainActor
    func createdApiCredentialComesBackFlaggedWithItsExpiry() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = ItemEditorViewModel(creatingApiCredential: "folder-1")
        #expect(editor.isApiCredential)
        #expect(!editor.isEditing)
        editor.name = "Stripe"
        editor.loginPassword = "sk_live_1"
        editor.loginUsername = "key-7"
        editor.loginUris[0].uri = "https://api.stripe.example"
        editor.expiry = "2031-04-01"
        editor.notes = "prod"
        editor.addCustomField(secret: true)
        editor.customFields[0].name = "Account ID"
        editor.customFields[0].value = "acct_1"

        let created = try #require(await editor.save(store: harness.store))
        #expect(created.isApiCredential)
        #expect(created.apiCredentialExpiry == "2031-04-01")
        #expect(created.folderId == "folder-1")
        #expect(created.notes == "prod")
        #expect(created.login?.password == "sk_live_1")
        #expect(created.login?.username == "key-7")
        #expect(created.login?.uris.first?.uri == "https://api.stripe.example")
        #expect(created.fields.contains { $0.name == "Account ID" && $0.fieldType == .hidden })
    }

    @Test
    @MainActor
    func createdApiCredentialWithoutExpiryHasNone() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = ItemEditorViewModel(creatingApiCredential: nil)
        editor.name = "Plain"
        editor.loginPassword = "token"
        let created = try #require(await editor.save(store: harness.store))
        #expect(created.isApiCredential)
        #expect(created.apiCredentialExpiry == nil)
    }

    @Test
    @MainActor
    func badExpiryIsRefusedAndNothingIsCreated() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = ItemEditorViewModel(creatingApiCredential: nil)
        editor.name = "Bad"
        editor.loginPassword = "token"
        editor.expiry = "2031-02-30"
        #expect(await editor.save(store: harness.store) == nil)
        #expect(editor.errorMessage != nil)
        #expect(harness.engine.createdNewItems.isEmpty)
    }

    @Test
    @MainActor
    func badExpiryIsRefusedOnEditToo() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker], expiry: nil)
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.expiry = "soon"
        #expect(await editor.save(store: harness.store) == nil)
        #expect(editor.errorMessage != nil)
        #expect(harness.engine.storedItems == [item])
    }

    @Test
    @MainActor
    func editorHidesTheMarkerAndExpiryFieldsButShowsTheRest() {
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        let editor = ItemEditorViewModel(editing: item)
        #expect(editor.isApiCredential)
        #expect(editor.expiry == "2031-04-01")
        #expect(editor.customFields.map(\.name) == ["Account ID"])
    }

    @Test
    @MainActor
    func editingRoundTripsMarkerAndUnknownFieldsWhenExpiryIsUntouched() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.name = "AWS prod"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.isApiCredential)
        #expect(updated.apiCredentialExpiry == "2031-04-01")
        #expect(updated.fields == item.fields)
        #expect(updated.name == "AWS prod")
    }

    @Test
    @MainActor
    func changedExpiryRewritesTheExpiresFieldOnly() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.expiry = "2032-01-15"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.apiCredentialExpiry == "2032-01-15")
        #expect(updated.fields == [marker, expires("2032-01-15"), unknown])
    }

    @Test
    @MainActor
    func clearedExpiryRemovesTheField() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.expiry = nil
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.apiCredentialExpiry == nil)
        #expect(updated.fields == [marker, unknown])
    }

    @Test
    @MainActor
    func addedExpiryAppendsAFieldAndKeepsTheMarker() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, unknown], expiry: nil)
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.expiry = "2033-06-30"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.isApiCredential)
        #expect(updated.apiCredentialExpiry == "2033-06-30")
        #expect(updated.fields.contains(marker))
        #expect(updated.fields.contains(unknown))
        #expect(updated.fields.filter { $0.name == "Expires" }.count == 1)
    }

    @Test
    @MainActor
    func editingTracksOriginalRowsThroughMarkerAndExpiryReinsertion() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let duplicate = FfiVaultField(name: nil, fieldType: .other(code: 211), value: nil, linkedId: nil)
        let hidden = FfiVaultField(name: nil, fieldType: .hidden, value: nil, linkedId: nil)
        let linked = FfiVaultField(name: nil, fieldType: .linked, value: nil, linkedId: 7)
        let expiry = "2031-07-29"
        let item = existing(
            fields: [unknown, marker, duplicate, expires(expiry), duplicate, hidden, linked],
            expiry: expiry
        )
        harness.engine.storedItems = [item]
        try await signedIn(harness)
        let editor = ItemEditorViewModel(editing: item)
        editor.removeCustomField(id: editor.customFields[0].id)
        editor.customFields.swapAt(0, 1)
        editor.customFields.swapAt(1, 2)
        editor.customFields[1].name = UUID().uuidString
        editor.customFields.insert(EditableCustomField(name: UUID().uuidString), at: 2)
        editor.customFields.insert(EditableCustomField(), at: 0)
        editor.expiry = "2032-03-15"

        let updated = try #require(await editor.save(store: harness.store))
        let sources = try #require(harness.engine.editedFieldSources)
        #expect(sources == [4, 1, 5, 3, nil, 2, 6])
        try #require(updated.fields.count == sources.count)
        let kept = updated.fields[0] == duplicate && updated.fields[1] == marker
            && updated.fields[2].fieldType == .hidden && updated.fields[3].value == editor.expiry
            && updated.fields[5] == duplicate && updated.fields[6] == linked
        #expect(kept)
    }

    @Test
    @MainActor
    func editingKeepsTheMarkerWhenTheUserRemovesEveryShownField() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [unknown, marker], expiry: nil)
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.removeCustomField(id: editor.customFields[0].id)
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.isApiCredential)
        #expect(updated.fields == [marker])
    }

    @MainActor
    private func savedFields(
        _ fields: [FfiVaultField],
        expiry: String?,
        edit: (ItemEditorViewModel) -> Void
    ) async throws -> [FfiVaultField] {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: fields, expiry: expiry)
        harness.engine.storedItems = [item]
        try await signedIn(harness)
        let editor = ItemEditorViewModel(editing: item)
        edit(editor)
        return try #require(await editor.save(store: harness.store)).fields
    }

    @Test
    @MainActor
    func unchangedExpiryKeepsEveryFieldAtItsIndexWhenOrdinaryFieldsComeFirst() async throws {
        let fields = [unknown, marker, expires("2031-04-01")]
        let saved = try await savedFields(fields, expiry: "2031-04-01") { $0.name = "AWS prod" }
        #expect(saved == fields)
    }

    @Test
    @MainActor
    func changedExpiryKeepsEveryFieldAtItsIndexWhenOrdinaryFieldsComeFirst() async throws {
        let fields = [unknown, marker, expires("2031-04-01")]
        let saved = try await savedFields(fields, expiry: "2031-04-01") { $0.expiry = "2032-01-15" }
        #expect(saved == [unknown, marker, expires("2032-01-15")])
    }

    @Test
    @MainActor
    func clearedExpiryKeepsEarlierFieldsAtTheirIndex() async throws {
        let fields = [unknown, marker, expires("2031-04-01")]
        let saved = try await savedFields(fields, expiry: "2031-04-01") { $0.expiry = nil }
        #expect(saved == [unknown, marker])
    }

    @Test
    @MainActor
    func addedExpiryGoesAfterEveryExistingField() async throws {
        let fields = [unknown, marker]
        let saved = try await savedFields(fields, expiry: nil) { $0.expiry = "2033-06-30" }
        #expect(saved == [unknown, marker, expires("2033-06-30")])
    }

    @Test
    @MainActor
    func fieldsBetweenHiddenOnesKeepTheirIndex() async throws {
        let other = FfiVaultField(name: "Region", fieldType: .text, value: "eu", linkedId: nil)
        let fields = [marker, unknown, expires("2031-04-01"), other]
        let saved = try await savedFields(fields, expiry: "2031-04-01") { $0.expiry = "2032-01-15" }
        #expect(saved == [marker, unknown, expires("2032-01-15"), other])
    }

    @Test
    @MainActor
    func iosEditorKeepsExpiryAsAnOrdinaryField() async throws {
        let item = existing(fields: [unknown, marker, expires("2031-04-01")], expiry: "2031-04-01")
        let editor = ItemEditorViewModel(editing: item, managesExpiry: false)
        #expect(editor.expiry == nil)
        #expect(editor.customFields.map(\.name) == ["Account ID", "Expires"])
        editor.customFields[1].value = "2034-02-02"
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedItems = [item]
        try await signedIn(harness)
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.fields == [unknown, marker, expires("2034-02-02")])
        #expect(updated.apiCredentialExpiry == "2034-02-02")
    }

    private func isExpires(_ field: FfiVaultField) -> Bool {
        field.name?.caseInsensitiveCompare("Expires") == .orderedSame
    }

    @Test
    @MainActor
    func expiryOnAnItemWithAMalformedExpiresFieldRewritesThatFieldInPlace() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("soon"), unknown], expiry: nil)
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        #expect(editor.customFields.map(\.name) == ["Account ID"])
        editor.expiry = "2032-01-15"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.fields == [marker, expires("2032-01-15"), unknown])
        #expect(updated.apiCredentialExpiry == "2032-01-15")
    }

    @Test
    @MainActor
    func expiryOnAMalformedExpiresFieldNamedInAnotherCaseKeepsItsName() async throws {
        let shouted = FfiVaultField(name: "EXPIRES", fieldType: .text, value: "next year", linkedId: nil)
        let saved = try await savedFields([unknown, shouted, marker], expiry: nil) { $0.expiry = "2033-06-30" }
        #expect(saved == [
            unknown,
            FfiVaultField(name: "EXPIRES", fieldType: .text, value: "2033-06-30", linkedId: nil),
            marker,
        ])
        #expect(saved.filter(isExpires).count == 1)
    }

    @Test
    @MainActor
    func untouchedExpiryKeepsAMalformedExpiresFieldUnchanged() async throws {
        let fields = [unknown, expires("soon"), marker]
        let saved = try await savedFields(fields, expiry: nil) { $0.name = "AWS prod" }
        #expect(saved == fields)
    }

    @Test
    @MainActor
    func expiryNextToAHiddenExpiresFieldIsRefused() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let secret = FfiVaultField(name: "Expires", fieldType: .hidden, value: "2031-04-01", linkedId: nil)
        let item = existing(fields: [marker, secret], expiry: nil)
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.expiry = "2032-01-15"
        #expect(await editor.save(store: harness.store) == nil)
        #expect(editor.errorMessage != nil)
        #expect(harness.engine.storedItems == [item])
    }

    @Test
    @MainActor
    func hiddenExpiresFieldRoundTripsWhenExpiryIsUntouched() async throws {
        let secret = FfiVaultField(name: "Expires", fieldType: .hidden, value: "2031-04-01", linkedId: nil)
        let fields = [marker, secret, unknown]
        let saved = try await savedFields(fields, expiry: nil) { $0.name = "AWS prod" }
        #expect(saved == fields)
    }

    @Test
    @MainActor
    func customExpiresFieldNextToAnExpiryIsRefusedOnEdit() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01")], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = ItemEditorViewModel(editing: item)
        editor.addCustomField()
        editor.customFields[0].name = "expires "
        editor.customFields[0].value = "2040-01-01"
        #expect(await editor.save(store: harness.store) == nil)
        #expect(editor.errorMessage != nil)
        #expect(harness.engine.storedItems == [item])
    }

    @Test
    @MainActor
    func customExpiresFieldNextToAnExpiryIsRefusedOnCreate() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = ItemEditorViewModel(creatingApiCredential: nil)
        editor.name = "Twice"
        editor.loginPassword = "token"
        editor.expiry = "2031-04-01"
        editor.addCustomField()
        editor.customFields[0].name = "Expires"
        editor.customFields[0].value = "2040-01-01"
        #expect(await editor.save(store: harness.store) == nil)
        #expect(editor.errorMessage != nil)
        #expect(harness.engine.createdNewItems.isEmpty)
    }

    @Test
    @MainActor
    func customExpiresFieldWithoutAnExpiryStillCreates() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = ItemEditorViewModel(creatingApiCredential: nil)
        editor.name = "Typed"
        editor.loginPassword = "token"
        editor.addCustomField()
        editor.customFields[0].name = "Expires"
        editor.customFields[0].value = "2031-04-01"
        let created = try #require(await editor.save(store: harness.store))
        #expect(created.fields.filter(isExpires).count == 1)
        #expect(created.apiCredentialExpiry == "2031-04-01")
    }

    @Test
    @MainActor
    func existingDuplicateExpiresFieldsStillSaveUnchanged() async throws {
        let fields = [marker, expires("2031-04-01"), unknown, expires("2032-01-15")]
        let saved = try await savedFields(fields, expiry: "2031-04-01") { $0.name = "AWS prod" }
        #expect(saved == fields)
    }

    @Test
    @MainActor
    func expiryDateConversionIsStrict() throws {
        #expect(ItemEditorViewModel.expiryDate(from: "2031-04-01") != nil)
        #expect(ItemEditorViewModel.expiryDate(from: "2031-02-30") == nil)
        #expect(ItemEditorViewModel.expiryDate(from: "soon") == nil)
        let date = try #require(ItemEditorViewModel.expiryDate(from: "2031-04-01"))
        #expect(ItemEditorViewModel.expiryString(from: date) == "2031-04-01")
    }
}
