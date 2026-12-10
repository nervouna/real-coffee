import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingSubtitleTests {
    private static let noteKeys: Set<String> = [
        "id", "name", "cipherType", "folderId", "favorite", "uris",
        "hasTotp", "score", "domainMatched", "matchedFields", "subtitle",
    ]

    private static func note(id: String, name: String, notes: String?, fields: [FfiVaultField]) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: "folder-1",
            cipherType: .secureNote,
            name: name,
            notes: notes,
            favorite: false,
            reprompt: nil,
            fields: fields,
            login: nil,
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    @MainActor
    private static func items() -> [FfiVaultItem] {
        [
            note(
                id: "note-text",
                name: "Memo text",
                notes: " ",
                fields: [FfiVaultField(name: "Label", fieldType: .text, value: "visible-label", linkedId: nil)]
            ),
            note(
                id: "note-hidden",
                name: "Memo hidden",
                notes: nil,
                fields: [FfiVaultField(name: "PIN", fieldType: .hidden, value: "hidden-value", linkedId: nil)]
            ),
            RepromptHost.repromptItem(),
        ]
    }

    @Test
    @MainActor
    func searchSummariesCarryTheListSubtitleUnderTheSubtitleKey() async throws {
        let host = try await RepromptHost(items: Self.items())
        defer { host.tearDown() }

        let (search, wire) = try await host.call("searchItems", ["query": .string("memo")])
        #expect(search.ok)
        guard case .array(let entries)? = repromptResultObject(search)["items"] else {
            Issue.record("items is not an array")
            return
        }
        var byId: [String: [String: JSONValue]] = [:]
        for case .object(let object) in entries {
            if case .string(let id)? = object["id"] {
                byId[id] = object
            }
        }
        let textNote = try #require(byId["note-text"])
        let hiddenNote = try #require(byId["note-hidden"])
        #expect(Set(textNote.keys) == Self.noteKeys)
        #expect(Set(hiddenNote.keys) == Self.noteKeys)
        #expect(textNote["subtitle"] == .string("visible-label"))
        #expect(hiddenNote["subtitle"] == .null)
        #expect(!wire.contains("hidden-value"))
    }

    @Test
    @MainActor
    func repromptItemsCarryOnlyTheirOwnValuesAsSubtitle() async throws {
        let host = try await RepromptHost(items: Self.items())
        defer { host.tearDown() }

        let (list, wire) = try await host.call("listItemsForUri", ["uri": .string("https://bank.example.com")])
        let summary = try #require(try list.decodeResult(NativeItemListResult.self).items.first)
        #expect(summary.id == "rp-1")
        #expect(summary.subtitle == "alice-rp")
        #expect(host.leakedSecrets(wire).isEmpty)
        #expect(!wire.contains("public-label"))
    }
}
