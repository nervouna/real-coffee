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
    }

    @Test
    @MainActor
    func structuredApiKeyParsesAndExportsDotEnv() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }

        let item = Self.apiKeyNote(
            id: "openai-prod",
            fields: [
                Self.field("provider", .text, "OpenAI"),
                Self.field("env", .text, "production"),
                Self.field("api_key", .hidden, "sk-proj-1234567890abcdef"),
                Self.field("base_url", .text, "https://api.openai.com/v1"),
                Self.field("scopes", .text, "responses:write,models:read"),
                Self.field("expires_at", .text, "2027-01-01"),
            ],
            notes: "Primary key"
        )
        harness.engine.storedItems = [item]
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        #expect(harness.store.isApiKeyNote(item))
        let extracted = try #require(harness.store.extractApiKeyNote(item))
        let details = StructuredApiKeyDetails.parse(from: item, extracted: extracted)
        #expect(details.provider == "OpenAI")
        #expect(details.env == "production")
        #expect(details.apiKey == "sk-proj-1234567890abcdef")
        #expect(details.baseUrl == "https://api.openai.com/v1")
        #expect(details.scopes == "responses:write,models:read")
        #expect(details.expiresAt == "2027-01-01")

        let dotEnv = StructuredApiKeyDetails.exportDotEnv(from: item, extracted: extracted)
        #expect(dotEnv.contains("PROVIDER=OpenAI"))
        #expect(dotEnv.contains("ENV=production"))
        #expect(dotEnv.contains("API_KEY=sk-proj-1234567890abcdef"))
        #expect(dotEnv.contains("BASE_URL=https://api.openai.com/v1"))
        #expect(dotEnv.contains("SCOPES=\"responses:write,models:read\"") || dotEnv.contains("SCOPES=responses:write,models:read"))
        #expect(dotEnv.contains("EXPIRES_AT=2027-01-01"))
    }

    private struct ApiKeyNoteFixture {
        let label: String
        let item: FfiVaultItem
        let expectedKey: String
    }

    private static func field(
        _ name: String?,
        _ fieldType: FfiFieldType,
        _ value: String?,
        linkedId: UInt32? = nil
    ) -> FfiVaultField {
        FfiVaultField(name: name, fieldType: fieldType, value: value, linkedId: linkedId)
    }

    private static func apiKeyNote(id: String, fields: [FfiVaultField], notes: String? = nil) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .secureNote,
            name: "Fixture \(id)",
            notes: notes,
            favorite: false,
            reprompt: nil,
            fields: fields,
            login: nil,
            secureNote: FfiVaultSecureNote(noteType: 0),
            card: nil,
            identity: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    private static let fixtures: [ApiKeyNoteFixture] = [
        ApiKeyNoteFixture(
            label: "hidden secret before api_key",
            item: apiKeyNote(id: "hidden-first", fields: [
                field("recovery_secret", .hidden, "rs-1111"),
                field("provider", .text, "Stripe"),
                field("api_key", .hidden, "sk-2222"),
            ]),
            expectedKey: "sk-2222"
        ),
        ApiKeyNoteFixture(
            label: "text token before hidden secrets",
            item: apiKeyNote(id: "text-token", fields: [
                field("token", .text, "  tok-3333  "),
                field("webhook_secret", .hidden, "wh-4444"),
                field("client_secret", .hidden, "cs-5555"),
            ]),
            expectedKey: "tok-3333"
        ),
        ApiKeyNoteFixture(
            label: "metadata aliases and duplicate names",
            item: apiKeyNote(id: "aliases", fields: [
                field("vendor", .text, "OpenAI"),
                field("environment", .text, "production"),
                field("endpoint", .hidden, "https://api.openai.example/v1"),
                field("api_key", .hidden, "sk-6666"),
                field("provider", .text, "Shadow Provider"),
                field("api_key", .hidden, "sk-dup-7777"),
                field("scope", .text, "read"),
            ]),
            expectedKey: "sk-6666"
        ),
        ApiKeyNoteFixture(
            label: "boolean, unnamed, linked and unknown field types",
            item: apiKeyNote(id: "mixed-types", fields: [
                field("legacy", .other(code: 9), "lg-8888"),
                field("rotated", .boolean, "true"),
                field("api_key", .hidden, "sk-9999"),
                field(nil, .boolean, "false"),
                field(nil, .text, "orphan"),
                field("empty_value", .text, nil),
                field("blank_secret", .hidden, ""),
                field("linked_user", .linked, nil, linkedId: 100),
            ]),
            expectedKey: "sk-9999"
        ),
        ApiKeyNoteFixture(
            label: "primary secret only in notes",
            item: apiKeyNote(
                id: "notes-only",
                fields: [
                    field("env", .text, "staging"),
                    field("rotated", .boolean, "false"),
                ],
                notes: "provider: Acme\ntoken: tok-notes-1212"
            ),
            expectedKey: "tok-notes-1212"
        ),
        ApiKeyNoteFixture(
            label: "env-style primary secret only in notes",
            item: apiKeyNote(
                id: "notes-env-key",
                fields: [
                    field("region", .text, "us-east-1"),
                ],
                notes: "OPENAI_API_KEY=\"sk-env-1616\"\nbase_url=https://api.example.test/v1"
            ),
            expectedKey: "sk-env-1616"
        ),
        ApiKeyNoteFixture(
            label: "hidden secret without a primary name",
            item: apiKeyNote(
                id: "hidden-unnamed-primary",
                fields: [
                    field("provider", .text, "Initech"),
                    field("client_secret", .hidden, "cs-1818"),
                ],
                notes: "Rotated yearly"
            ),
            expectedKey: "cs-1818"
        ),
        ApiKeyNoteFixture(
            label: "token line in notes next to a text extra",
            item: apiKeyNote(
                id: "notes-token-extra",
                fields: [
                    field("account", .text, "acct-2020"),
                    field("rotated", .boolean, "true"),
                ],
                notes: "token: tok-original-2121"
            ),
            expectedKey: "tok-original-2121"
        ),
        ApiKeyNoteFixture(
            label: "hidden endpoint as the primary next to a base_url field",
            item: apiKeyNote(id: "hidden-endpoint-primary", fields: [
                field("endpoint", .hidden, "ep-secret-2424"),
                field("base_url", .text, "https://api.example.test/v2"),
            ]),
            expectedKey: "ep-secret-2424"
        ),
        ApiKeyNoteFixture(
            label: "1Password API credential",
            item: apiKeyNote(id: "one-password", fields: [
                field("type", .text, "API Credential"),
                field("username", .text, "svc-user"),
                field("password", .hidden, "pw-1313"),
                field("credential", .text, "cred-1414"),
                field("hostname", .text, "api.example.com"),
            ]),
            expectedKey: "cred-1414"
        ),
    ]

    @MainActor
    private static func signedInHarness() async throws -> iOSTestStoreHarness {
        let harness = iOSTestStoreHarness.make()
        harness.engine.storedItems = fixtures.map(\.item)
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        return harness
    }

    @Test
    @MainActor
    func everyApiKeyNoteFixtureParsesItsExpectedPrimarySecret() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        for fixture in Self.fixtures {
            let extracted = try #require(harness.store.extractApiKeyNote(fixture.item), "\(fixture.label)")
            let details = StructuredApiKeyDetails.parse(from: fixture.item, extracted: extracted)
            #expect(details.apiKey == fixture.expectedKey, "\(fixture.label)")
        }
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
