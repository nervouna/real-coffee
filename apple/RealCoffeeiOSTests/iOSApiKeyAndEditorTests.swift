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

    private static func fixture(_ id: String) throws -> FfiVaultItem {
        try #require(fixtures.first(where: { $0.item.id == id })).item
    }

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
    func savingAnUneditedApiKeyNoteKeepsEveryFieldAndTheParsedPrimarySecret() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        for fixture in Self.fixtures {
            let extracted = try #require(harness.store.extractApiKeyNote(fixture.item), "\(fixture.label)")
            let before = StructuredApiKeyDetails.parse(from: fixture.item, extracted: extracted)
            #expect(before.apiKey == fixture.expectedKey, "\(fixture.label)")

            let editor = StructuredApiKeyEditorViewModel(editing: fixture.item, extracted: extracted)
            #expect(editor.apiKey == fixture.expectedKey, "\(fixture.label)")
            let saved = try #require(await editor.save(store: harness.store), "\(fixture.label)")

            #expect(saved.fields == fixture.item.fields, "\(fixture.label)")
            #expect(saved.notes == fixture.item.notes, "\(fixture.label)")
            let after = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
            #expect(after == before, "\(fixture.label)")
        }
    }

    @Test
    @MainActor
    func editingThePrimarySecretRewritesOnlyTheParsedFieldAndKeepsItsType() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let expectations: [(id: String, newKey: String, expectedFields: [FfiVaultField])] = [
            ("hidden-first", "sk-rotated", [
                Self.field("recovery_secret", .hidden, "rs-1111"),
                Self.field("provider", .text, "Stripe"),
                Self.field("api_key", .hidden, "sk-rotated"),
            ]),
            ("text-token", "tok-rotated", [
                Self.field("token", .text, "tok-rotated"),
                Self.field("webhook_secret", .hidden, "wh-4444"),
                Self.field("client_secret", .hidden, "cs-5555"),
            ]),
            ("notes-only", "tok-notes-rotated", [
                Self.field("env", .text, "staging"),
                Self.field("rotated", .boolean, "false"),
                Self.field("token", .hidden, "tok-notes-rotated"),
            ]),
        ]

        for expectation in expectations {
            let item = try Self.fixture(expectation.id)
            let editor = StructuredApiKeyEditorViewModel(
                editing: item,
                extracted: harness.store.extractApiKeyNote(item)
            )
            editor.apiKey = expectation.newKey
            let saved = try #require(await editor.save(store: harness.store), "\(expectation.id)")

            #expect(saved.fields == expectation.expectedFields, "\(expectation.id)")
            #expect(saved.notes == item.notes, "\(expectation.id)")
            let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
            #expect(reparsed.apiKey == expectation.newKey, "\(expectation.id)")
        }
    }

    @MainActor
    private static func displayedValues(of editor: StructuredApiKeyEditorViewModel) -> [String] {
        [editor.apiKey, editor.provider, editor.env, editor.baseUrl, editor.scopes, editor.expiresAt]
    }

    private static func slotValues(of details: StructuredApiKeyDetails) -> [String] {
        [details.apiKey, details.provider, details.env, details.baseUrl, details.scopes, details.expiresAt]
    }

    @Test
    @MainActor
    func rewritingTheNotesKeepsTheNotesDerivedKeyAndMetadataTheEditorDisplays() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let notesOnlyFields = [
            Self.field("env", .text, "staging"),
            Self.field("rotated", .boolean, "false"),
            Self.field("token", .hidden, "tok-notes-1212"),
            Self.field("provider", .text, "Acme"),
        ]
        let cases: [(id: String, change: String, notes: String, expectedFields: [FfiVaultField])] = [
            ("notes-only", "cleared", "", notesOnlyFields),
            ("notes-only", "without key lines", "Rotated quarterly", notesOnlyFields),
            ("notes-only", "with other values", "provider: Initech\ntoken: tok-notes-other", notesOnlyFields),
            ("notes-env-key", "cleared", "", [
                Self.field("region", .text, "us-east-1"),
                Self.field("OPENAI_API_KEY", .hidden, "sk-env-1616"),
                Self.field("base_url", .text, "https://api.example.test/v1"),
            ]),
            ("notes-env-key", "with an outranking token line", "token: tok-pasted", [
                Self.field("region", .text, "us-east-1"),
                Self.field("api_key", .hidden, "sk-env-1616"),
                Self.field("base_url", .text, "https://api.example.test/v1"),
            ]),
        ]

        for testCase in cases {
            let label = "\(testCase.id), notes \(testCase.change)"
            let item = try Self.fixture(testCase.id)
            let editor = StructuredApiKeyEditorViewModel(
                editing: item,
                extracted: harness.store.extractApiKeyNote(item)
            )
            let displayed = Self.displayedValues(of: editor)
            editor.notes = testCase.notes
            let saved = try #require(await editor.save(store: harness.store), "\(label)")

            #expect(saved.notes == (testCase.notes.isEmpty ? nil : testCase.notes), "\(label)")
            #expect(saved.fields == testCase.expectedFields, "\(label)")
            #expect(harness.store.isApiKeyNote(saved), "\(label)")
            let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
            #expect(Self.slotValues(of: reparsed) == displayed, "\(label)")
        }
    }

    @Test
    @MainActor
    func editingNotesThatStillYieldEveryDisplayedValueAddsNoField() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let cases: [(id: String, change: String, notes: String)] = [
            ("notes-only", "line appended", "provider: Acme\ntoken: tok-notes-1212\nRotated quarterly"),
            ("notes-only", "lines reordered", "Owner: platform team\n\ntoken: tok-notes-1212\nprovider: Acme"),
            (
                "notes-env-key",
                "lines reordered and requoted",
                "base_url=https://api.example.test/v1\n# rotate yearly\nexport OPENAI_API_KEY='sk-env-1616'"
            ),
            ("hidden-unnamed-primary", "with a lower-ranked secret line", "Rotated yearly\naccess_key: ak-1919"),
        ]

        for testCase in cases {
            let label = "\(testCase.id), notes \(testCase.change)"
            let item = try Self.fixture(testCase.id)
            let editor = StructuredApiKeyEditorViewModel(
                editing: item,
                extracted: harness.store.extractApiKeyNote(item)
            )
            let displayed = Self.displayedValues(of: editor)
            editor.notes = testCase.notes
            let saved = try #require(await editor.save(store: harness.store), "\(label)")

            #expect(saved.notes == testCase.notes, "\(label)")
            #expect(saved.fields == item.fields, "\(label)")
            let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
            #expect(Self.slotValues(of: reparsed) == displayed, "\(label)")
        }
    }

    @Test
    @MainActor
    func notesThatOutrankAFieldBackedPrimaryKeepTheDisplayedKey() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let item = try Self.fixture("hidden-unnamed-primary")
        let editor = StructuredApiKeyEditorViewModel(
            editing: item,
            extracted: harness.store.extractApiKeyNote(item)
        )
        let displayed = Self.displayedValues(of: editor)
        editor.notes = "Rotated yearly\ntoken: tok-pasted"
        let saved = try #require(await editor.save(store: harness.store))

        #expect(saved.notes == "Rotated yearly\ntoken: tok-pasted")
        #expect(saved.fields == [
            Self.field("provider", .text, "Initech"),
            Self.field("client_secret", .hidden, "cs-1818"),
            Self.field("api_key", .hidden, "cs-1818"),
        ])
        let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
        #expect(Self.slotValues(of: reparsed) == displayed)
    }

    @Test
    @MainActor
    func renamingAnExtraOntoASlotKeepsTheDisplayedValue() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let cases: [(id: String, extra: String, newName: String, newValue: String, expectedFields: [FfiVaultField])] = [
            ("notes-token-extra", "account", "token", "tok-renamed-2222", [
                Self.field("token", .hidden, "tok-original-2121"),
                Self.field("token", .text, "tok-renamed-2222"),
                Self.field("rotated", .boolean, "true"),
            ]),
            ("notes-env-key", "region", "token", "tok-renamed-2323", [
                Self.field("api_key", .hidden, "sk-env-1616"),
                Self.field("token", .text, "tok-renamed-2323"),
            ]),
            ("notes-env-key", "region", "endpoint", "https://shadow.example.test", [
                Self.field("base_url", .text, "https://api.example.test/v1"),
                Self.field("endpoint", .text, "https://shadow.example.test"),
            ]),
            ("one-password", "password", "token", "tok-renamed-2525", [
                Self.field("type", .text, "API Credential"),
                Self.field("username", .text, "svc-user"),
                Self.field("credential", .hidden, "cred-1414"),
                Self.field("token", .hidden, "tok-renamed-2525"),
                Self.field("credential", .text, "cred-1414"),
                Self.field("hostname", .text, "api.example.com"),
            ]),
        ]

        for testCase in cases {
            let label = "\(testCase.id), \(testCase.extra) renamed to \(testCase.newName)"
            let item = try Self.fixture(testCase.id)
            let editor = StructuredApiKeyEditorViewModel(
                editing: item,
                extracted: harness.store.extractApiKeyNote(item)
            )
            let displayed = Self.displayedValues(of: editor)
            let extra = try #require(editor.extraFields.firstIndex(where: { $0.name == testCase.extra }), "\(label)")
            editor.extraFields[extra].name = testCase.newName
            editor.extraFields[extra].value = testCase.newValue
            let saved = try #require(await editor.save(store: harness.store), "\(label)")

            #expect(editor.errorMessage == nil, "\(label)")
            #expect(saved.notes == item.notes, "\(label)")
            #expect(saved.fields == testCase.expectedFields, "\(label)")
            let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
            #expect(Self.slotValues(of: reparsed) == displayed, "\(label)")
        }
    }

    @Test
    @MainActor
    func notesThatMoveThePrimaryKeepTheDisplayedFieldBackedMetadata() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let item = try Self.fixture("hidden-endpoint-primary")
        let editor = StructuredApiKeyEditorViewModel(
            editing: item,
            extracted: harness.store.extractApiKeyNote(item)
        )
        let displayed = Self.displayedValues(of: editor)
        editor.notes = "token: tok-pasted"
        let saved = try #require(await editor.save(store: harness.store))

        #expect(editor.errorMessage == nil)
        #expect(saved.fields == [
            Self.field("base_url", .text, "https://api.example.test/v2"),
            Self.field("endpoint", .hidden, "ep-secret-2424"),
            Self.field("base_url", .text, "https://api.example.test/v2"),
            Self.field("api_key", .hidden, "ep-secret-2424"),
        ])
        let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
        #expect(Self.slotValues(of: reparsed) == displayed)
    }

    @Test
    @MainActor
    func addingAHiddenExtraKeepsTheNotesDerivedPrimarySecret() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let item = try Self.fixture("notes-env-key")
        let editor = StructuredApiKeyEditorViewModel(
            editing: item,
            extracted: harness.store.extractApiKeyNote(item)
        )
        let displayed = Self.displayedValues(of: editor)
        editor.addExtraField()
        editor.extraFields[editor.extraFields.count - 1].name = "webhook_secret"
        editor.extraFields[editor.extraFields.count - 1].value = "wh-1717"
        editor.extraFields[editor.extraFields.count - 1].secret = true
        let saved = try #require(await editor.save(store: harness.store))

        #expect(saved.notes == item.notes)
        #expect(saved.fields == [
            Self.field("region", .text, "us-east-1"),
            Self.field("OPENAI_API_KEY", .hidden, "sk-env-1616"),
            Self.field("webhook_secret", .hidden, "wh-1717"),
        ])
        let reparsed = StructuredApiKeyDetails.parse(from: saved, extracted: harness.store.extractApiKeyNote(saved))
        #expect(Self.slotValues(of: reparsed) == displayed)
    }

    @Test
    @MainActor
    func editingExtraFieldsKeepsBooleanTypesAndLeavesOtherFieldsUntouched() async throws {
        let harness = try await Self.signedInHarness()
        defer { harness.cleanup() }

        let item = try Self.fixture("mixed-types")
        let editor = StructuredApiKeyEditorViewModel(
            editing: item,
            extracted: harness.store.extractApiKeyNote(item)
        )
        let rotated = try #require(editor.extraFields.firstIndex(where: { $0.name == "rotated" }))
        editor.extraFields[rotated].value = "false"
        let orphan = try #require(editor.extraFields.first(where: { $0.value == "orphan" }))
        editor.removeExtraField(id: orphan.id)
        editor.addExtraField()
        editor.extraFields[editor.extraFields.count - 1].name = "added_secret"
        editor.extraFields[editor.extraFields.count - 1].value = "as-1515"
        editor.extraFields[editor.extraFields.count - 1].secret = true

        let saved = try #require(await editor.save(store: harness.store))

        #expect(saved.fields == [
            Self.field("legacy", .other(code: 9), "lg-8888"),
            Self.field("rotated", .boolean, "false"),
            Self.field("api_key", .hidden, "sk-9999"),
            Self.field(nil, .boolean, "false"),
            Self.field("empty_value", .text, nil),
            Self.field("blank_secret", .hidden, ""),
            Self.field("linked_user", .linked, nil, linkedId: 100),
            Self.field("added_secret", .hidden, "as-1515"),
        ])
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
