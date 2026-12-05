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
                hostExecutablePath: "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
            )
        }

        let validId = "aaaabbbbccccddddeeeeffffgggghhhh"
        let hostPath = "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
        let manifest = try NativeMessagingManifestInstaller.makeManifest(
            extensionId: validId,
            hostExecutablePath: hostPath
        )

        #expect(manifest.name == "io.damao.realcoffee")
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
        let hostPath = "/tmp/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"

        let results = try NativeMessagingManifestInstaller.installManifest(
            extensionId: validId,
            hostExecutablePath: hostPath,
            applicationSupportDirectory: tempAppSupport
        )
        #expect(results.map(\.browser) == NativeMessagingBrowser.supported)

        let installed = try NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(installed == NativeMessagingBrowser.supported)

        let chromeManifestURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        let data = try Data(contentsOf: chromeManifestURL)
        let decoded = try JSONDecoder().decode(NativeMessagingHostManifest.self, from: data)
        #expect(decoded.name == "io.damao.realcoffee")
        #expect(decoded.path == hostPath)
        #expect(decoded.allowedOrigins == ["chrome-extension://\(validId)/"])

        let removed = try NativeMessagingManifestInstaller.removeManifests(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(removed.count == NativeMessagingBrowser.supported.count)

        let afterRemoval = try NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(afterRemoval.isEmpty)
    }

    @Test
    func supportedBrowsersAreExactlyTheVerifiedOnes() {
        #expect(NativeMessagingBrowser.supported == [.chrome])
        #expect(NativeMessagingBrowser.unsupported == [.chromium, .brave, .arc, .edge])
    }

    #if os(macOS)
    @Test
    func everySupportedBrowserIsAdmittedByTheParentRequirement() throws {
        for browser in NativeMessagingBrowser.supported {
            let identifier = try #require(browser.verifiedBundleIdentifier)
            #expect(ChromeCodeSignatureParentChecker.requirementString.contains("identifier \"\(identifier)\""))
        }
        for browser in NativeMessagingBrowser.unsupported {
            #expect(browser.verifiedBundleIdentifier == nil)
        }
    }
    #endif

    @Test
    func installWritesOnlySupportedBrowsersAndRemovesStaleManifestsOnly() throws {
        let fileManager = FileManager.default
        let tempAppSupport = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-stale-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppSupport) }

        let staleManifest = Data("{}".utf8)
        let otherManifest = Data("other".utf8)
        var otherFiles: [URL] = []
        for browser in [NativeMessagingBrowser.brave, .edge, .arc] {
            let ours = try NativeMessagingManifestInstaller.manifestURL(
                for: browser,
                applicationSupportDirectory: tempAppSupport
            )
            try fileManager.createDirectory(
                at: ours.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try staleManifest.write(to: ours)
            let other = ours.deletingLastPathComponent().appendingPathComponent("com.example.other.json")
            try otherManifest.write(to: other)
            otherFiles.append(other)
        }

        let results = try NativeMessagingManifestInstaller.installManifest(
            extensionId: "aaaabbbbccccddddeeeeffffgggghhhh",
            hostExecutablePath: "/tmp/host",
            applicationSupportDirectory: tempAppSupport
        )
        #expect(results.map(\.browser) == NativeMessagingBrowser.supported)

        for browser in NativeMessagingBrowser.unsupported {
            let ours = try NativeMessagingManifestInstaller.manifestURL(
                for: browser,
                applicationSupportDirectory: tempAppSupport
            )
            #expect(!fileManager.fileExists(atPath: ours.path))
        }
        for other in otherFiles {
            #expect(try Data(contentsOf: other) == otherManifest)
            #expect(fileManager.fileExists(atPath: other.deletingLastPathComponent().path))
        }
        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        #expect(fileManager.fileExists(atPath: chromeURL.path))
    }

    @Test
    func removeStaleManifestsToleratesMissingDirectories() throws {
        let tempAppSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-stale-missing-\(UUID().uuidString)", isDirectory: true)
        let removed = try NativeMessagingManifestInstaller.removeStaleManifests(
            applicationSupportDirectory: tempAppSupport
        )
        #expect(removed.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: tempAppSupport.path))
    }

    @Test
    func resolveBundledHostPathPrefersHelperAppOverLegacyPath() throws {
        let fileManager = FileManager.default
        let tempAppURL = fileManager.temporaryDirectory
            .appendingPathComponent("RealCoffeeTest-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppURL) }

        let helperAppURL = tempAppURL
            .appendingPathComponent("Contents/Helpers/RealCoffeeNativeMessagingHost.app", isDirectory: true)
        let helperMacOSURL = helperAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fileManager.createDirectory(at: helperMacOSURL, withIntermediateDirectories: true)

        let bundle = try #require(Bundle(url: tempAppURL))
        #expect(
            NativeMessagingManifestInstaller.resolveBundledHostPath(
                bundle: bundle,
                fileManager: fileManager
            ) == nil
        )

        let helperExecutableURL = helperMacOSURL.appendingPathComponent("RealCoffeeNativeMessagingHost", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: helperExecutableURL)
        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helperExecutableURL.path)
        #expect(
            NativeMessagingManifestInstaller.resolveBundledHostPath(
                bundle: bundle,
                fileManager: fileManager
            ) == nil
        )

        let legacyExecutableURL = tempAppURL
            .appendingPathComponent("Contents/Helpers/RealCoffeeNativeMessagingHost", isDirectory: false)
        try Data("#!/bin/sh\n".utf8).write(to: legacyExecutableURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: legacyExecutableURL.path)
        #expect(
            NativeMessagingManifestInstaller.resolveBundledHostPath(
                bundle: bundle,
                fileManager: fileManager
            ) == legacyExecutableURL.path
        )

        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperExecutableURL.path)
        #expect(
            NativeMessagingManifestInstaller.resolveBundledHostPath(
                bundle: bundle,
                fileManager: fileManager
            ) == helperExecutableURL.path
        )
    }
}
