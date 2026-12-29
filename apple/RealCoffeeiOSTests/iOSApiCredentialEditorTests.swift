import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSApiCredentialEditorTests {
    private let marker = FfiVaultField(
        name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil
    )
    private let unknown = FfiVaultField(
        name: "Account ID", fieldType: .other(code: 9), value: "1234", linkedId: nil
    )

    private func expires(_ value: String) -> FfiVaultField {
        FfiVaultField(name: "Expires", fieldType: .text, value: value, linkedId: nil)
    }

    private func existing(fields: [FfiVaultField], expiry: String?) -> FfiVaultItem {
        iOSTestFixtures.login(
            id: "api-1",
            name: "AWS",
            username: "AKIA123",
            password: "secret-1",
            uri: "https://api.aws.example",
            fields: fields,
            notes: "rotate yearly",
            isApiCredential: true,
            apiCredentialExpiry: expiry
        )
    }

    @MainActor
    private func signedIn(_ harness: iOSTestStoreHarness) async throws {
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
    }

    @Test
    @MainActor
    func newApiCredentialModeCreatesAFlaggedItemWithItsExpiry() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        try await signedIn(harness)

        let editor = iOSItemEditorSheet.makeViewModel(mode: .createApiCredential, initialFolderId: "folder-1")
        #expect(editor.isApiCredential)
        editor.name = "Stripe"
        editor.loginPassword = "sk_live_1"
        editor.loginUsername = "key-7"
        editor.loginUris[0].uri = "https://api.stripe.example"
        editor.expiry = "2031-04-01"
        editor.addCustomField(secret: true)
        editor.customFields[0].name = "Account ID"
        editor.customFields[0].value = "acct_1"

        let created = try #require(await editor.save(store: harness.store))
        #expect(created.isApiCredential)
        #expect(created.apiCredentialExpiry == "2031-04-01")
        #expect(created.folderId == "folder-1")
        #expect(created.login?.password == "sk_live_1")
        #expect(created.fields.contains { $0.name == "Account ID" && $0.fieldType == .hidden })
    }

    @Test
    @MainActor
    func editingKeepsTheMarkerAndUnknownFieldsWhenExpiryIsUntouched() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = iOSItemEditorSheet.makeViewModel(mode: .edit(item), initialFolderId: nil)
        #expect(editor.expiry == "2031-04-01")
        #expect(editor.customFields.map(\.name) == ["Account ID"])
        editor.name = "AWS prod"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.fields == item.fields)
        let expected: [UInt32?] = (item.login?.uris ?? []).indices.map { UInt32($0) }
        let endpointSources = try #require(harness.engine.editedUriSources)
        #expect(endpointSources == expected)
        #expect(updated.isApiCredential)
    }

    @Test
    @MainActor
    func changedExpiryChangesOnlyTheExpiresField() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let editor = iOSItemEditorSheet.makeViewModel(mode: .edit(item), initialFolderId: nil)
        editor.expiry = "2032-01-15"
        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.apiCredentialExpiry == "2032-01-15")
        #expect(updated.fields == [marker, expires("2032-01-15"), unknown])
    }

    @Test
    @MainActor
    func clearedExpiryRemovesTheFieldAndAddedExpiryAppendsIt() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let item = existing(fields: [marker, expires("2031-04-01"), unknown], expiry: "2031-04-01")
        harness.engine.storedItems = [item]
        try await signedIn(harness)

        let clearing = iOSItemEditorSheet.makeViewModel(mode: .edit(item), initialFolderId: nil)
        clearing.expiry = nil
        let cleared = try #require(await clearing.save(store: harness.store))
        #expect(cleared.apiCredentialExpiry == nil)
        let clearedSources = try #require(harness.engine.editedFieldSources)
        #expect(clearedSources == [0, 2])
        #expect(cleared.fields == [marker, unknown])

        let adding = iOSItemEditorSheet.makeViewModel(mode: .edit(cleared), initialFolderId: nil)
        adding.expiry = "2033-06-30"
        let added = try #require(await adding.save(store: harness.store))
        let addedSources = try #require(harness.engine.editedFieldSources)
        #expect(addedSources == [0, 1, nil])
        #expect(added.apiCredentialExpiry == "2033-06-30")
        #expect(added.fields == [marker, unknown, expires("2033-06-30")])
    }
}
