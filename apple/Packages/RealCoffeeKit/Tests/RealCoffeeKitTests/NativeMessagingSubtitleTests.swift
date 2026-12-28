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
    func dotenvSearchReturnsCountsWithoutSourceOrNewMetadata() async throws {
        let body = "# HeaderMarker\nSERVICE_PORT=ValueMarker\nSERVICE_PORT= # TailMarker"
        let existing = Self.note(id: "old", name: "Memo", notes: body, fields: [])
        var standard = Self.note(id: "new", name: "Memo", notes: body, fields: [])
        standard.secureNote = FfiVaultSecureNote(noteType: 0)
        var guarded = Self.note(id: "guarded", name: "Memo", notes: "SERVICE_PORT=ValueMarker", fields: [])
        guarded.reprompt = 1
        let notes = [
            existing, standard, guarded,
            Self.note(id: "one", name: "Memo", notes: "REGION=ValueMarker", fields: []),
            Self.note(id: "bad", name: "Memo", notes: "BAD-NAME=InvalidMarker", fields: []),
            Self.note(id: "prose", name: "Memo", notes: "Ordinary line\nOther text", fields: []),
        ]
        let host = try await RepromptHost(items: notes)
        defer { host.tearDown() }

        let (all, wire) = try await host.call("searchItems", ["query": .string("memo")])
        let summaries = try all.decodeResult(NativeItemListResult.self).items
        let byId = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
        #expect(byId.count == notes.count)
        #expect(byId["old"]?.subtitle == "2 variables")
        #expect(byId["new"]?.subtitle == "2 variables")
        #expect(byId["one"]?.subtitle == "1 variable")
        #expect(byId["bad"]?.subtitle == nil)
        #expect(byId["guarded"]?.subtitle == nil)
        #expect(byId["prose"]?.subtitle == "Ordinary line")

        let (search, matchedWire) = try await host.call("searchItems", ["query": .string("service_port")])
        let hits = try search.decodeResult(NativeItemListResult.self).items
        #expect(Set(hits.map(\.id)) == ["old", "new"])
        #expect(Set(hits.map(\.score)).count == 1)
        #expect(hits.allSatisfy { $0.matchedFields == ["notes"] && $0.subtitle == "2 variables" })
        guard case .array(let entries)? = repromptResultObject(search)["items"] else {
            Issue.record("items is not an array")
            return
        }
        for case .object(let entry) in entries {
            #expect(Set(entry.keys) == Self.noteKeys)
        }
        for marker in ["SERVICE_PORT", "REGION", "HeaderMarker", "ValueMarker", "TailMarker", "InvalidMarker"] {
            let disclosed = wire.contains(marker) || matchedWire.contains(marker)
            #expect(!disclosed)
        }
        for query in ["ValueMarker", "HeaderMarker", "TailMarker", "InvalidMarker", "memo ValueMarker"] {
            let (response, _) = try await host.call("searchItems", ["query": .string(query)])
            let matches = try response.decodeResult(NativeItemListResult.self).items
            #expect(matches.isEmpty)
        }
        #expect(host.engine.createItemCallCount == 0)
        let unchanged = host.engine.storedItems == notes
        #expect(unchanged)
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
