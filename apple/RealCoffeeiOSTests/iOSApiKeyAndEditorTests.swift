import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffeeiOS

@Suite
struct iOSApiKeyAndEditorTests {
    @Test
    @MainActor
    func everyEditorFieldChangesTheEditFingerprintSoTypingCountsAsActivity() {
        let login = ItemEditorViewModel(creating: .login)
        var seen: Set<Int> = [login.editFingerprint]
        let mutations: [(ItemEditorViewModel) -> Void] = [
            { $0.name = "GitHub" },
            { $0.notes = "note" },
            { $0.loginUsername = "octocat" },
            { $0.loginPassword = "hunter2" },
            { $0.loginTotp = "JBSWY3DPEHPK3PXP" },
            { $0.loginUris[0].uri = "https://github.com" },
            { $0.addCustomField() },
            { $0.favorite = true },
            { $0.cardNumber = "4111" },
            { $0.identityEmail = "a@example.com" },
        ]
        for mutate in mutations {
            mutate(login)
            #expect(seen.insert(login.editFingerprint).inserted)
        }
        #expect(login.editFingerprint == login.editFingerprint)

        let apiKey = StructuredApiKeyEditorViewModel()
        var apiSeen: Set<Int> = [apiKey.editFingerprint]
        let apiMutations: [(StructuredApiKeyEditorViewModel) -> Void] = [
            { $0.name = "OpenAI" },
            { $0.provider = "OpenAI" },
            { $0.apiKey = "sk-1" },
            { $0.scopes = "read" },
            { $0.addExtraField() },
        ]
        for mutate in apiMutations {
            mutate(apiKey)
            #expect(apiSeen.insert(apiKey.editFingerprint).inserted)
        }
    }

    @Test
    @MainActor
    func structuredApiKeyCreatesValidSecureNoteAndExportsDotEnv() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let editor = StructuredApiKeyEditorViewModel()
        editor.name = "OpenAI Prod"
        editor.provider = "OpenAI"
        editor.env = "production"
        editor.apiKey = "sk-proj-1234567890abcdef"
        editor.baseUrl = "https://api.openai.com/v1"
        editor.scopes = "responses:write,models:read"
        editor.expiresAt = "2027-01-01"
        editor.notes = "Primary key"
        editor.favorite = true

        let created = try #require(await editor.save(store: harness.store))
        #expect(created.cipherType == .secureNote)
        #expect(harness.store.isApiKeyNote(created))

        let extracted = try #require(harness.store.extractApiKeyNote(created))
        let details = StructuredApiKeyDetails.parse(from: created, extracted: extracted)
        #expect(details.provider == "OpenAI")
        #expect(details.env == "production")
        #expect(details.apiKey == "sk-proj-1234567890abcdef")
        #expect(details.baseUrl == "https://api.openai.com/v1")
        #expect(details.scopes == "responses:write,models:read")
        #expect(details.expiresAt == "2027-01-01")

        let dotEnv = StructuredApiKeyDetails.exportDotEnv(from: created, extracted: extracted)
        #expect(dotEnv.contains("PROVIDER=OpenAI"))
        #expect(dotEnv.contains("ENV=production"))
        #expect(dotEnv.contains("API_KEY=sk-proj-1234567890abcdef"))
        #expect(dotEnv.contains("BASE_URL=https://api.openai.com/v1"))
        #expect(dotEnv.contains("SCOPES=\"responses:write,models:read\"") || dotEnv.contains("SCOPES=responses:write,models:read"))
        #expect(dotEnv.contains("EXPIRES_AT=2027-01-01"))
    }

    @Test
    @MainActor
    func editingStructuredApiKeyPreservesUntouchedMetadataAndUnknownFields() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let existing = FfiVaultItem(
            id: "api-1",
            organizationId: "org-42",
            folderId: nil,
            cipherType: .secureNote,
            name: "Stripe API",
            notes: "Legacy note",
            favorite: false,
            reprompt: 1,
            fields: [
                FfiVaultField(name: "type", fieldType: .text, value: "api_credential", linkedId: nil),
                FfiVaultField(name: "provider", fieldType: .text, value: "Stripe", linkedId: nil),
                FfiVaultField(name: "api_key", fieldType: .hidden, value: "sk_live_old_9999", linkedId: nil),
                FfiVaultField(name: "custom_other", fieldType: .other(code: 9), value: "kept", linkedId: nil),
            ],
            login: nil,
            secureNote: FfiVaultSecureNote(noteType: 0),
            card: nil,
            identity: nil,
            passwordHistory: [],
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

        let editor = StructuredApiKeyEditorViewModel(editing: existing, extracted: harness.store.extractApiKeyNote(existing))
        editor.env = "staging"
        editor.apiKey = "sk_live_new_1234"
        editor.scopes = "charges:read"
        editor.favorite = true

        let updated = try #require(await editor.save(store: harness.store))
        #expect(updated.organizationId == "org-42")
        #expect(updated.reprompt == 1)
        #expect(updated.collectionIds == ["col-1"])
        #expect(updated.favorite)
        let hasCustomOther = updated.fields.contains {
            $0.name == "custom_other" && $0.fieldType == .other(code: 9) && $0.value == "kept"
        }
        let hasTypeMarker = updated.fields.contains {
            $0.name == "type" && $0.value == "api_credential"
        }
        #expect(hasCustomOther)
        #expect(hasTypeMarker)

        let details = StructuredApiKeyDetails.parse(from: updated, extracted: harness.store.extractApiKeyNote(updated))
        #expect(details.provider == "Stripe")
        #expect(details.env == "staging")
        #expect(details.apiKey == "sk_live_new_1234")
        #expect(details.scopes == "charges:read")
    }

    @Test
    @MainActor
    func itemEditorCreatesLoginCardIdentityAndSecureNote() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let loginEditor = ItemEditorViewModel(creating: .login)
        loginEditor.name = "GitHub"
        loginEditor.loginUsername = "octocat"
        loginEditor.loginPassword = "Str0ng!Login#2026"
        loginEditor.loginUris = [EditableLoginUri(uri: "https://github.com")]
        let login = try #require(await loginEditor.save(store: harness.store))
        #expect(login.cipherType == .login)
        #expect(login.login?.username == "octocat")

        let cardEditor = ItemEditorViewModel(creating: .card)
        cardEditor.name = "Work Card"
        cardEditor.cardBrand = "Mastercard"
        cardEditor.cardNumber = "5555444433332222"
        let card = try #require(await cardEditor.save(store: harness.store))
        #expect(card.cipherType == .card)
        #expect(card.card?.brand == "Mastercard")

        let identityEditor = ItemEditorViewModel(creating: .identity)
        identityEditor.name = "Work Identity"
        identityEditor.identityFirstName = "Alice"
        identityEditor.identityEmail = "alice@work.example"
        let identity = try #require(await identityEditor.save(store: harness.store))
        #expect(identity.cipherType == .identity)
        #expect(identity.identity?.email == "alice@work.example")

        let noteEditor = ItemEditorViewModel(creating: .secureNote)
        noteEditor.name = "SSH Recovery"
        noteEditor.notes = "Backup details"
        let note = try #require(await noteEditor.save(store: harness.store))
        #expect(note.cipherType == .secureNote)
        #expect(note.notes == "Backup details")
    }

    @Test
    @MainActor
    func editorPreservesPasskeysAndSplitViewModelDeletesPasskeyOniOS() async throws {
        let harness = iOSTestStoreHarness.make()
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
            rpId: "example.org",
            userHandle: "dXNlci0y",
            userName: "alice",
            counter: "0",
            rpName: "Example",
            userDisplayName: nil,
            discoverable: "true",
            creationDate: "2026-12-05T01:00:00Z"
        )
        let existing = FfiVaultItem(
            id: "ios-passkeys",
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
        editor.loginPassword = "NewPassword!2"
        let edited = try #require(await editor.save(store: harness.store))
        #expect(edited.login?.fido2Credentials.count == 2)

        let splitViewModel = VaultSplitViewModel()
        await splitViewModel.deletePasskey(at: 0, from: edited, store: harness.store)
        #expect(splitViewModel.errorMessage == nil)

        let updated = try #require(harness.store.items.first(where: { $0.id == "ios-passkeys" }))
        #expect(updated.login?.username == "octocat")
        #expect(updated.login?.password == "NewPassword!2")
        #expect(updated.login?.totp == "GEZDGNBVGY3TQOJQ")
        #expect(updated.login?.fido2Credentials == [passkeyTwo])
    }
}
