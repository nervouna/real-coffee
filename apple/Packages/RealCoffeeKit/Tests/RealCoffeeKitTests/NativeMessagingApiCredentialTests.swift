import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingApiCredentialTests {
    private static func apiCredentialItem() throws -> FfiVaultItem {
        let built = try newApiCredentialItem(
            name: "Deploy Token",
            login: FfiVaultLogin(
                username: "AKIAEXAMPLE",
                password: "ApiCredentialCanary8W3",
                totp: nil,
                uris: [FfiVaultLoginUri(uri: "https://api.example.com", matchType: nil)],
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            expiry: "2031-04-01",
            extraFields: []
        )
        return FfiVaultItem(
            id: "api-1",
            organizationId: built.organizationId,
            folderId: built.folderId,
            cipherType: built.cipherType,
            name: built.name,
            notes: built.notes,
            favorite: built.favorite,
            reprompt: built.reprompt,
            fields: built.fields,
            login: built.login,
            secureNote: built.secureNote,
            card: built.card,
            identity: built.identity,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil,
            isApiCredential: true,
            apiCredentialExpiry: "2031-04-01"
        )
    }

    private static func summaries(_ host: RepromptHost) async throws -> [String: [String: JSONValue]] {
        let (search, _) = try await host.call("searchItems", ["query": .string("")])
        guard case .array(let entries)? = repromptResultObject(search)["items"] else {
            Issue.record("items is not an array")
            return [:]
        }
        var byId: [String: [String: JSONValue]] = [:]
        for case .object(let object) in entries {
            if case .string(let id)? = object["id"] {
                byId[id] = object
            }
        }
        return byId
    }

    @Test
    @MainActor
    func summaryMarksAnApiCredentialAndLeavesAPlainLoginUnmarked() async throws {
        let host = try await RepromptHost(items: [try Self.apiCredentialItem(), RepromptHost.plainItem()])
        defer { host.tearDown() }

        let (_, wire) = try await host.call("searchItems", ["query": .string("")])
        #expect(wire.contains("\"isApiCredential\":true"))

        let byId = try await Self.summaries(host)
        let api = try #require(byId["api-1"])
        let plain = try #require(byId["plain-1"])
        #expect(api["isApiCredential"] == .bool(true))
        #expect(plain["isApiCredential"] != .bool(true))
    }

    @Test
    @MainActor
    func detailCarriesTheFlagAndExpiryOfAnApiCredential() async throws {
        let host = try await RepromptHost(items: [try Self.apiCredentialItem(), RepromptHost.plainItem()])
        defer { host.tearDown() }

        let (apiResponse, apiWire) = try await host.call("getItem", ["id": .string("api-1")])
        let api = repromptResultObject(apiResponse)
        #expect(api["isApiCredential"] == .bool(true))
        #expect(api["apiCredentialExpiry"] == .string("2031-04-01"))
        #expect(apiWire.contains("\"isApiCredential\":true"))
        #expect(apiWire.contains("\"apiCredentialExpiry\":\"2031-04-01\""))

        let (plainResponse, plainWire) = try await host.call("getItem", ["id": .string("plain-1")])
        let plain = repromptResultObject(plainResponse)
        #expect(plain["isApiCredential"] != .bool(true))
        #expect(plain["apiCredentialExpiry"] == nil)
        #expect(!plainWire.contains("\"isApiCredential\":true"))
    }
}
