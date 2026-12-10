import CryptoKit
import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct FixedExtensionIdTests {
    private static func manifestKey() throws -> String {
        let manifestURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("extension/manifest.json", isDirectory: false)
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL))
        let manifest = try #require(object as? [String: Any])
        return try #require(manifest["key"] as? String)
    }

    private static func extensionId(fromKey key: String) throws -> String {
        let der = try #require(Data(base64Encoded: key))
        let digest = SHA256.hash(data: der).prefix(16)
        return digest.flatMap { byte in [byte >> 4, byte & 0x0f] }
            .map { String(UnicodeScalar(97 + $0)) }
            .joined()
    }

    @Test
    func fixedExtensionIdIsTheOneTheManifestKeyYields() throws {
        let key = try Self.manifestKey()
        #expect(try Self.extensionId(fromKey: key) == NativeMessagingManifestInstaller.fixedExtensionId)
        #expect(NativeMessagingManifestInstaller.isValidExtensionId(NativeMessagingManifestInstaller.fixedExtensionId))
    }

    @Test
    func changingOneCharacterOfTheKeyChangesTheId() throws {
        let key = try Self.manifestKey()
        let index = key.index(key.startIndex, offsetBy: 10)
        let flipped = key[index] == "A" ? "B" : "A"
        var altered = key
        altered.replaceSubrange(index...index, with: String(flipped))
        #expect(try Self.extensionId(fromKey: altered) != NativeMessagingManifestInstaller.fixedExtensionId)
    }
}
