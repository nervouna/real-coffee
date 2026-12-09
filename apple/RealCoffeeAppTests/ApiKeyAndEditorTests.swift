import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct ApiKeyAndEditorTests {
    @Test
    @MainActor
    func extractsSecureNoteWithHiddenFieldsAsApiKeyNote() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let note = TestFixtures.secureNote(
            id: "api-fixture",
            name: "Anthropic Production",
            notes: "Production cluster",
            fields: [
                FfiVaultField(name: "API Key", fieldType: .hidden, value: "sk-ant-1234567890abcdef", linkedId: nil),
                FfiVaultField(name: "org_id", fieldType: .text, value: "org-42", linkedId: nil),
                FfiVaultField(name: "webhook_secret", fieldType: .hidden, value: "whsec_abcdef1234", linkedId: nil),
            ],
            favorite: true
        )
        harness.engine.storedItems = [note]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let created = try #require(harness.store.items.first)
        #expect(created.cipherType == .secureNote)
        #expect(harness.store.isApiKeyNote(created))

        let extracted = try #require(harness.store.extractApiKeyNote(created))
        #expect(extracted.fields.count == 3)
        #expect(extracted.fields[0].name == "API Key")
        #expect(extracted.fields[0].isSecret)
        #expect(extracted.fields[0].maskedValue == "sk-a••••cdef")
        #expect(extracted.fields[1].name == "org_id")
        #expect(!extracted.fields[1].isSecret)
        #expect(extracted.fields[2].name == "webhook_secret")
        #expect(extracted.fields[2].isSecret)
    }

    @Test
    @MainActor
    func itemEditorPreservesUntouchedMetadataAndCustomFields() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let existing = FfiVaultItem(
            id: "existing-1",
            organizationId: "org-99",
            folderId: nil,
            cipherType: .login,
            name: "GitHub",
            notes: "Initial note",
            favorite: false,
            reprompt: 1,
            fields: [
                FfiVaultField(name: "recovery", fieldType: .hidden, value: "code-999", linkedId: nil),
            ],
            login: FfiVaultLogin(
                username: "octocat",
                password: "OldPassword!1",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [FfiVaultLoginUri(uri: "https://github.com", matchType: nil)],
                passwordRevisionDate: "2026-01-01T00:00:00Z",
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            passwordHistory: [
                FfiVaultPasswordHistory(password: "OlderPassword", lastUsedDate: "2025-01-01T00:00:00Z"),
            ],
            collectionIds: ["col-1"],
            revisionDate: "2026-10-01T00:00:00Z",
            creationDate: "2025-01-01T00:00:00Z",
            deletedDate: nil
        )
        harness.engine.storedItems = [existing]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: existing)
        editor.name = "GitHub Enterprise"
        editor.loginPassword = "NewPassword!2026"

        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.name == "GitHub Enterprise")
        #expect(updated.organizationId == "org-99")
        #expect(updated.reprompt == 1)
        #expect(updated.collectionIds == ["col-1"])
        #expect(updated.passwordHistory.count == 1)
        #expect(updated.login?.password == "NewPassword!2026")
        #expect(updated.login?.passwordRevisionDate == "2026-01-01T00:00:00Z")
        #expect(updated.fields.count == 1)
        #expect(updated.fields.first?.fieldType == .hidden)
    }

    @Test
    @MainActor
    func nonDestructiveApiKeyEditPreservesFieldsAndMetadata() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let apiItem = TestFixtures.secureNote(
            id: "api-existing",
            name: "Stripe API",
            notes: "STRIPE_ENV=production\nEndpoint: https://api.stripe.com",
            fields: [
                FfiVaultField(name: "type", fieldType: .text, value: "api_credential", linkedId: nil),
                FfiVaultField(name: "API Key", fieldType: .hidden, value: "sk_live_secret_9999", linkedId: nil),
                FfiVaultField(name: "custom_other", fieldType: .other(code: 9), value: "preserved", linkedId: nil),
            ],
            favorite: false
        )
        harness.engine.storedItems = [apiItem]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: apiItem)
        editor.name = "Stripe API Prod"
        editor.favorite = true

        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.name == "Stripe API Prod")
        #expect(updated.favorite)
        #expect(updated.cipherType == .secureNote)
        #expect(updated.fields.count == 3)
        #expect(updated.fields[2].fieldType == .other(code: 9))
        #expect(harness.store.isApiKeyNote(updated))
        let extracted = try #require(harness.store.extractApiKeyNote(updated))
        #expect(extracted.fields.contains(where: { $0.name == "API Key" && $0.value == "sk_live_secret_9999" }))
    }

    @Test
    @MainActor
    func editorPreservesPasskeysAndSplitViewModelDeletesPasskeyWithoutLosingLoginFields() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }

        let passkeyOne = FfiVaultFido2Credential(
            credentialId: "11111111-1111-4111-8111-111111111111",
            keyType: "public-key",
            keyAlgorithm: "ECDSA",
            keyCurve: "P-256",
            keyValue: "dGVzdC1rZXktMQ",
            rpId: "github.com",
            userHandle: "dXNlci0x",
            userName: "octocat",
            counter: "0",
            rpName: "GitHub",
            userDisplayName: "Octocat",
            discoverable: "true",
            creationDate: "2026-12-05T00:00:00Z"
        )
        let passkeyTwo = FfiVaultFido2Credential(
            credentialId: "22222222-2222-4222-8222-222222222222",
            keyType: "public-key",
            keyAlgorithm: "ECDSA",
            keyCurve: "P-256",
            keyValue: "dGVzdC1rZXktMg",
            rpId: "gist.github.com",
            userHandle: "dXNlci0y",
            userName: "octocat-gist",
            counter: "0",
            rpName: "Gist",
            userDisplayName: nil,
            discoverable: "true",
            creationDate: "2026-12-05T01:00:00Z"
        )
        let existing = FfiVaultItem(
            id: "gh-passkeys",
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: "GitHub",
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: FfiVaultLogin(
                username: "octocat",
                password: "OldPassword!1",
                totp: "GEZDGNBVGY3TQOJQ",
                uris: [FfiVaultLoginUri(uri: "https://github.com", matchType: nil)],
                passwordRevisionDate: nil,
                fido2Credentials: [passkeyOne, passkeyTwo]
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
        harness.engine.storedItems = [existing]

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = ItemEditorViewModel(editing: existing)
        editor.loginPassword = "UpdatedPassword!2"
        let edited = try #require(await editor.save(store: harness.store))
        #expect(edited.login?.password == "UpdatedPassword!2")
        #expect(edited.login?.fido2Credentials.count == 2)

        let splitViewModel = VaultSplitViewModel()
        await splitViewModel.deletePasskey(at: 0, from: edited, store: harness.store)
        #expect(splitViewModel.errorMessage == nil)

        let updated = try #require(harness.store.items.first(where: { $0.id == "gh-passkeys" }))
        #expect(updated.login?.username == "octocat")
        #expect(updated.login?.password == "UpdatedPassword!2")
        #expect(updated.login?.totp == "GEZDGNBVGY3TQOJQ")
        #expect(updated.login?.fido2Credentials == [passkeyTwo])
    }

    @Test
    @MainActor
    func newItemRepromptToggleBuildsOneWhenOnAndNilWhenOff() async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let on = ItemEditorViewModel(creating: .login)
        #expect(!on.reprompt)
        on.name = "Guarded"
        on.reprompt = true
        let createdOn = try #require(await on.save(store: harness.store))
        #expect(createdOn.reprompt == 1)

        let off = ItemEditorViewModel(creating: .login)
        off.name = "Open"
        let createdOff = try #require(await off.save(store: harness.store))
        #expect(createdOff.reprompt == nil)
    }

    @Test
    @MainActor
    func editedItemRepromptToggleWritesZeroWhenTurnedOff() async throws {
        let updated = try await saveEdited(reprompt: 1) { editor in
            #expect(editor.reprompt)
            editor.reprompt = false
        }
        #expect(updated.reprompt == 0)
    }

    @Test
    @MainActor
    func editedItemRepromptToggleWritesOneWhenTurnedOn() async throws {
        let updated = try await saveEdited(reprompt: 0) { editor in
            #expect(!editor.reprompt)
            editor.reprompt = true
        }
        #expect(updated.reprompt == 1)
    }

    @Test(arguments: [UInt8?.none, UInt8?.some(2)])
    @MainActor
    func editedItemWithUntouchedRepromptToggleKeepsStoredValue(stored: UInt8?) async throws {
        let updated = try await saveEdited(reprompt: stored) { editor in
            editor.name = "Renamed"
        }
        #expect(updated.name == "Renamed")
        #expect(updated.reprompt == stored)
    }

    @Test
    @MainActor
    func repromptToggleChangesEditFingerprint() {
        var item = TestFixtures.login(id: "fp-1", name: "Fingerprint")
        item.reprompt = 1
        let editor = ItemEditorViewModel(editing: item)
        let initial = editor.editFingerprint
        editor.reprompt = false
        #expect(editor.editFingerprint != initial)
        editor.reprompt = true
        #expect(editor.editFingerprint == initial)
    }

    @MainActor
    private func saveEdited(
        reprompt: UInt8?,
        change: (ItemEditorViewModel) -> Void
    ) async throws -> FfiVaultItem {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        var existing = TestFixtures.login(id: "reprompt-1", name: "Guarded")
        existing.reprompt = reprompt
        harness.engine.storedItems = [existing]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let editor = ItemEditorViewModel(editing: existing)
        change(editor)
        return try #require(await editor.save(store: harness.store))
    }
}
