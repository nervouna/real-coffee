import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct DevIdentityTrustTests {
    static let identityPairs: [(String?, String?, Bool)] = [
        ("io.damao.realcoffee", "io.damao.realcoffee.native-messaging-host", true),
        ("io.damao.realcoffee.dev", "io.damao.realcoffee.dev.native-messaging-host", true),
        ("io.damao.realcoffee", "io.damao.realcoffee.dev.native-messaging-host", false),
        ("io.damao.realcoffee.dev", "io.damao.realcoffee.native-messaging-host", false),
        ("io.damao.realcoffee", "io.damao.realcoffee.native-messaging-host.dev", false),
        ("io.damao.realcoffee", nil, false),
        (nil, "io.damao.realcoffee.native-messaging-host", false),
        ("io.damao.realcoffee", "io.damao.realcoffee.native-messaging-hostdev", false),
        ("io.damao.realcoffee.dev.dev", "io.damao.realcoffee.dev.dev.native-messaging-host", false),
        ("io.damao.realcoffeedev", "io.damao.realcoffeedev.native-messaging-host", false),
        ("io.damao.realcoffee.devx", "io.damao.realcoffee.devx.native-messaging-host", false),
    ]

    @Test(arguments: identityPairs)
    func helperLookupAcceptsOnlyTheHelperOfTheSameBuildFlavor(
        appIdentifier: String?,
        helperIdentifier: String?,
        accepted: Bool
    ) throws {
        let fixture = try BundleFixture()
        defer { fixture.cleanup() }
        let app = try fixture.makeApp(named: "app", appIdentifier: appIdentifier, helperIdentifier: helperIdentifier)

        let trusted = BundledNativeMessagingHost.trustedHostPath(bundle: app)

        #expect(trusted == (accepted ? fixture.hostPath(in: app) : nil))
    }

    @Test
    @MainActor
    func canonicalAppNeverRegistersADevHelperAndReclaimsTheManifestFromAWorktreeBuild() throws {
        let fixture = try BundleFixture()
        defer { fixture.cleanup() }
        let worktree = try fixture.makeApp(
            named: "worktree",
            appIdentifier: "io.damao.realcoffee.dev",
            helperIdentifier: "io.damao.realcoffee.dev.native-messaging-host"
        )
        let installed = try fixture.makeApp(
            named: "installed",
            appIdentifier: "io.damao.realcoffee",
            helperIdentifier: "io.damao.realcoffee.native-messaging-host"
        )
        let carryingDevHelper = try fixture.makeApp(
            named: "carrying-dev-helper",
            appIdentifier: "io.damao.realcoffee",
            helperIdentifier: "io.damao.realcoffee.dev.native-messaging-host"
        )

        let worktreeBridge = BrowserBridgeViewModel(
            hostBinaryPath: BundledNativeMessagingHost.trustedHostPath(bundle: worktree),
            applicationSupportDirectory: fixture.applicationSupport
        )
        worktreeBridge.installManifest()
        #expect(worktreeBridge.errorMessage == nil)
        #expect(try fixture.registeredHostPaths() == [fixture.hostPath(in: worktree)])

        #expect(
            BundledNativeMessagingHost.migrateInstalledManifests(
                bundle: carryingDevHelper,
                applicationSupportDirectory: fixture.applicationSupport
            ).isEmpty
        )
        let carryingDevHelperBridge = BrowserBridgeViewModel(
            hostBinaryPath: BundledNativeMessagingHost.trustedHostPath(bundle: carryingDevHelper),
            applicationSupportDirectory: fixture.applicationSupport
        )
        carryingDevHelperBridge.installManifest()
        #expect(carryingDevHelperBridge.errorMessage != nil)
        #expect(try fixture.registeredHostPaths() == [fixture.hostPath(in: worktree)])

        let reclaimed = BundledNativeMessagingHost.migrateInstalledManifests(
            bundle: installed,
            applicationSupportDirectory: fixture.applicationSupport
        )
        #expect(reclaimed.count == NativeMessagingBrowser.supported.count)
        #expect(try fixture.registeredHostPaths() == [fixture.hostPath(in: installed)])

        #expect(
            BundledNativeMessagingHost.migrateInstalledManifests(
                bundle: carryingDevHelper,
                applicationSupportDirectory: fixture.applicationSupport
            ).isEmpty
        )
        #expect(try fixture.registeredHostPaths() == [fixture.hostPath(in: installed)])
    }

    @Test
    func launchMigrationMovesAForeignExtensionIdOnlyForATrustedBuild() throws {
        let fixture = try BundleFixture()
        defer { fixture.cleanup() }
        let installed = try fixture.makeApp(
            named: "installed",
            appIdentifier: "io.damao.realcoffee",
            helperIdentifier: "io.damao.realcoffee.native-messaging-host"
        )
        let carryingDevHelper = try fixture.makeApp(
            named: "carrying-dev-helper",
            appIdentifier: "io.damao.realcoffee",
            helperIdentifier: "io.damao.realcoffee.dev.native-messaging-host"
        )
        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: fixture.applicationSupport
        )
        try FileManager.default.createDirectory(
            at: chromeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let foreign = NativeMessagingHostManifest(
            path: fixture.hostPath(in: installed),
            allowedOrigins: ["chrome-extension://aaaabbbbccccddddeeeeffffgggghhhh/"]
        )
        let foreignBytes = try JSONEncoder().encode(foreign)
        try foreignBytes.write(to: chromeURL)

        #expect(
            BundledNativeMessagingHost.migrateInstalledManifests(
                bundle: carryingDevHelper,
                applicationSupportDirectory: fixture.applicationSupport
            ).isEmpty
        )
        #expect(try Data(contentsOf: chromeURL) == foreignBytes)

        #expect(
            BundledNativeMessagingHost.migrateInstalledManifests(
                bundle: installed,
                applicationSupportDirectory: fixture.applicationSupport
            ) == [chromeURL]
        )
        let migrated = try JSONDecoder().decode(
            NativeMessagingHostManifest.self,
            from: Data(contentsOf: chromeURL)
        )
        #expect(migrated.allowedOrigins == ["chrome-extension://docnifcdoocmdlcjdkplndedljbedjfo/"])
    }

    @Test
    func nativeMessagingCallerRequirementTrustsNoRealCoffeeIdentity() {
        #expect(!ChromeCodeSignatureParentChecker.requirementString.contains("io.damao.realcoffee"))
    }
}

private struct BundleFixture {
    let root: URL
    let applicationSupport: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-dev-identity-\(UUID().uuidString)", isDirectory: true)
        applicationSupport = root.appendingPathComponent("ApplicationSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: applicationSupport, withIntermediateDirectories: true)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func makeApp(named name: String, appIdentifier: String?, helperIdentifier: String?) throws -> Bundle {
        let appURL = root.appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("RealCoffee.app", isDirectory: true)
        try writeBundle(at: appURL, identifier: appIdentifier, executable: "RealCoffee")
        try writeBundle(
            at: appURL.appendingPathComponent("Contents/Helpers/RealCoffeeNativeMessagingHost.app", isDirectory: true),
            identifier: helperIdentifier,
            executable: "RealCoffeeNativeMessagingHost"
        )
        return try #require(Bundle(url: appURL))
    }

    func hostPath(in app: Bundle) -> String {
        app.bundleURL.appendingPathComponent(
            "Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost",
            isDirectory: false
        ).path
    }

    func registeredHostPaths() throws -> Set<String> {
        var paths = Set<String>()
        for browser in NativeMessagingBrowser.supported {
            let url = try NativeMessagingManifestInstaller.manifestURL(
                for: browser,
                applicationSupportDirectory: applicationSupport
            )
            let manifest = try JSONDecoder().decode(NativeMessagingHostManifest.self, from: Data(contentsOf: url))
            paths.insert(manifest.path)
        }
        return paths
    }

    private func writeBundle(at url: URL, identifier: String?, executable: String) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        var info: [String: Any] = [
            "CFBundleExecutable": executable,
            "CFBundlePackageType": "APPL",
        ]
        info["CFBundleIdentifier"] = identifier
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist", isDirectory: false))
        let executableURL = macOS.appendingPathComponent(executable, isDirectory: false)
        try Data().write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }
}
