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

        let validId = NativeMessagingManifestInstaller.fixedExtensionId
        let hostPath = "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
        let manifest = try NativeMessagingManifestInstaller.makeManifest(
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

        let validId = NativeMessagingManifestInstaller.fixedExtensionId
        let hostPath = "/tmp/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"

        let results = try NativeMessagingManifestInstaller.installManifest(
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

    private static let currentHostPath =
        "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
    private static let fixedOrigin = "chrome-extension://docnifcdoocmdlcjdkplndedljbedjfo/"
    private static let legacyHostPath = "/Applications/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost"

    private func writeFile(_ contents: String, to url: URL) throws -> Data {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(contents.utf8)
        try data.write(to: url)
        return data
    }

    @Test
    func migrationRewritesAStaleChromeHostPathAndKeepsEveryOtherManifestField() throws {
        let fileManager = FileManager.default
        let tempAppSupport = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-migrate-stale-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppSupport) }

        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        _ = try writeFile(
            """
            {"name":"io.damao.realcoffee","description":"Hand edited","path":"\(Self.legacyHostPath)",\
            "type":"stdio","allowed_origins":["chrome-extension://docnifcdoocmdlcjdkplndedljbedjfo/"]}
            """,
            to: chromeURL
        )

        let rewritten = try NativeMessagingManifestInstaller.migrateInstalledManifests(
            hostExecutablePath: Self.currentHostPath,
            applicationSupportDirectory: tempAppSupport
        )

        #expect(rewritten == [chromeURL])
        let migrated = try JSONDecoder().decode(
            NativeMessagingHostManifest.self,
            from: Data(contentsOf: chromeURL)
        )
        #expect(
            migrated == NativeMessagingHostManifest(
                name: "io.damao.realcoffee",
                description: "Hand edited",
                path: Self.currentHostPath,
                type: "stdio",
                allowedOrigins: [Self.fixedOrigin]
            )
        )
        #expect(
            try NativeMessagingManifestInstaller.migrateInstalledManifests(
                hostExecutablePath: Self.currentHostPath,
                applicationSupportDirectory: tempAppSupport
            ).isEmpty
        )
    }

    @Test
    func migrationRepointsAManifestThatNamesAnotherExtensionIdAtTheFixedOne() throws {
        let fileManager = FileManager.default
        let tempAppSupport = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-migrate-origin-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppSupport) }

        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        _ = try writeFile(
            """
            {"name":"io.damao.realcoffee","description":"Hand edited","path":"\(Self.currentHostPath)",\
            "type":"stdio","allowed_origins":["chrome-extension://aaaabbbbccccddddeeeeffffgggghhhh/"]}
            """,
            to: chromeURL
        )

        let rewritten = try NativeMessagingManifestInstaller.migrateInstalledManifests(
            hostExecutablePath: Self.currentHostPath,
            applicationSupportDirectory: tempAppSupport
        )

        #expect(rewritten == [chromeURL])
        let migrated = try JSONDecoder().decode(
            NativeMessagingHostManifest.self,
            from: Data(contentsOf: chromeURL)
        )
        #expect(migrated.allowedOrigins == [Self.fixedOrigin])
        #expect(migrated.description == "Hand edited")
        #expect(migrated.path == Self.currentHostPath)
    }

    @Test
    func migrationLeavesCurrentForeignAndUnsupportedManifestsByteIdentical() throws {
        let fileManager = FileManager.default
        let tempAppSupport = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-migrate-untouched-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppSupport) }

        #expect(
            try NativeMessagingManifestInstaller.migrateInstalledManifests(
                hostExecutablePath: Self.currentHostPath,
                applicationSupportDirectory: tempAppSupport
            ).isEmpty
        )
        #expect(!fileManager.fileExists(atPath: tempAppSupport.path))

        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        let currentBytes = try writeFile(
            """
            {
              "type" : "stdio",
              "path" : "\(Self.currentHostPath)",
              "name" : "io.damao.realcoffee",
              "allowed_origins" : [ "chrome-extension://docnifcdoocmdlcjdkplndedljbedjfo/" ],
              "description" : "Real Coffee Vaultwarden Native Messaging Host"
            }
            """,
            to: chromeURL
        )
        let foreignURL = chromeURL.deletingLastPathComponent().appendingPathComponent("com.example.other.json")
        let foreignBytes = try writeFile(
            """
            {"name":"com.example.other","description":"Other","path":"\(Self.legacyHostPath)",\
            "type":"stdio","allowed_origins":["chrome-extension://aaaabbbbccccddddeeeeffffgggghhhh/"]}
            """,
            to: foreignURL
        )
        var unsupportedBytes: [URL: Data] = [:]
        for browser in NativeMessagingBrowser.unsupported {
            let url = try NativeMessagingManifestInstaller.manifestURL(
                for: browser,
                applicationSupportDirectory: tempAppSupport
            )
            unsupportedBytes[url] = try writeFile(
                """
                {"name":"io.damao.realcoffee","description":"Stale","path":"\(Self.legacyHostPath)",\
                "type":"stdio","allowed_origins":["chrome-extension://aaaabbbbccccddddeeeeffffgggghhhh/"]}
                """,
                to: url
            )
        }

        let rewritten = try NativeMessagingManifestInstaller.migrateInstalledManifests(
            hostExecutablePath: Self.currentHostPath,
            applicationSupportDirectory: tempAppSupport
        )

        #expect(rewritten.isEmpty)
        #expect(try Data(contentsOf: chromeURL) == currentBytes)
        #expect(try Data(contentsOf: foreignURL) == foreignBytes)
        for (url, bytes) in unsupportedBytes {
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test
    func migrationLeavesAFileAtOurFilenameAloneWhenItIsNotRealCoffeesManifest() throws {
        let fileManager = FileManager.default
        let tempAppSupport = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-migrate-notours-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: tempAppSupport) }

        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        let candidates = [
            """
            {"name":"com.example.other","description":"Other","path":"\(Self.legacyHostPath)",\
            "type":"stdio","allowed_origins":["chrome-extension://aaaabbbbccccddddeeeeffffgggghhhh/"]}
            """,
            "not json",
        ]
        for contents in candidates {
            let bytes = try writeFile(contents, to: chromeURL)
            let rewritten = try NativeMessagingManifestInstaller.migrateInstalledManifests(
                hostExecutablePath: Self.currentHostPath,
                applicationSupportDirectory: tempAppSupport
            )
            #expect(rewritten.isEmpty)
            #expect(try Data(contentsOf: chromeURL) == bytes)
        }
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
