import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct NativeMessagingManifestInstallerTests {
    @Test
    func validatesChromeExtensionIdFormat() {
        let valid = "abcdefghijklmnopponmlkjihgfedcba"
        #expect(NativeMessagingManifestInstaller.isValidExtensionId(valid))

        #expect(!NativeMessagingManifestInstaller.isValidExtensionId(""))
        #expect(!NativeMessagingManifestInstaller.isValidExtensionId("abcdefghijklmnop"))
        #expect(!NativeMessagingManifestInstaller.isValidExtensionId("ABCDEFGHIJKLMNOPPONMLKJIHGFEDCBA"))
        #expect(!NativeMessagingManifestInstaller.isValidExtensionId("qbcdefghijklmnopponmlkjihgfedcba"))
        #expect(!NativeMessagingManifestInstaller.isValidExtensionId("1bcdefghijklmnopponmlkjihgfedcba"))
        #expect(!NativeMessagingManifestInstaller.isValidExtensionId("abcdefghijklmnopponmlkjihgfedcbab"))
    }

    @Test
    func makeManifestRejectsInvalidExtensionIdAndBuildsExpectedPayload() throws {
        #expect(throws: NativeMessagingManifestError.invalidExtensionId("bad-id")) {
            _ = try NativeMessagingManifestInstaller.makeManifest(
                extensionId: "bad-id",
                hostExecutablePath: "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost"
            )
        }

        let validId = "aaaabbbbccccddddeeeeffffgggghhhh"
        let hostPath = "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost"
        let manifest = try NativeMessagingManifestInstaller.makeManifest(
            extensionId: validId,
            hostExecutablePath: hostPath
        )

        #expect(manifest.name == "com.nervouna.realcoffee")
        #expect(manifest.path == hostPath)
        #expect(manifest.type == "stdio")
        #expect(manifest.allowedOrigins == ["chrome-extension://\(validId)/"])

        let encoded = try JSONEncoder().encode(manifest)
        let jsonObject = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(jsonObject?["allowed_origins"] as? [String] == ["chrome-extension://\(validId)/"])
    }

    @Test
    func installReadAndRemoveManifestsInTemporaryDirectory() throws {
        let tempAppSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-manifest-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAppSupport) }

        let validId = "aaaabbbbccccddddeeeeffffgggghhhh"
        let hostPath = "/tmp/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost"

        let results = try NativeMessagingManifestInstaller.installManifest(
            extensionId: validId,
            hostExecutablePath: hostPath,
            applicationSupportDirectory: tempAppSupport
        )
        #expect(results.count == NativeMessagingBrowser.allCases.count)

        let installed = try NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(Set(installed) == Set(NativeMessagingBrowser.allCases))

        let chromeManifestURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        let data = try Data(contentsOf: chromeManifestURL)
        let decoded = try JSONDecoder().decode(NativeMessagingHostManifest.self, from: data)
        #expect(decoded.name == "com.nervouna.realcoffee")
        #expect(decoded.path == hostPath)
        #expect(decoded.allowedOrigins == ["chrome-extension://\(validId)/"])

        let removed = try NativeMessagingManifestInstaller.removeManifests(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(removed.count == NativeMessagingBrowser.allCases.count)

        let afterRemoval = try NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(afterRemoval.isEmpty)
    }
}
