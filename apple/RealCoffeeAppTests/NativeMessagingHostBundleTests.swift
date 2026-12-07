import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct NativeMessagingHostBundleTests {
    @Test
    func appBundleEmbedsExecutableNativeMessagingHost() throws {
        let resolvedPath = NativeMessagingManifestInstaller.resolveBundledHostPath(bundle: .main)
        #expect(resolvedPath != nil)
        if let resolvedPath {
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDirectory))
            #expect(!isDirectory.boolValue)
            #expect(FileManager.default.isExecutableFile(atPath: resolvedPath))
            #expect(
                resolvedPath.hasSuffix(
                    "Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
                )
            )
        }

        let helperAppURL = Bundle.main.bundleURL.appendingPathComponent(
            "Contents/Helpers/RealCoffeeNativeMessagingHost.app",
            isDirectory: true
        )
        let helperBundle = try #require(Bundle(url: helperAppURL))
        #expect(helperBundle.bundleIdentifier == "io.damao.realcoffee.dev.native-messaging-host")
        #expect(helperBundle.infoDictionary?["CFBundlePackageType"] as? String == "APPL")
        #expect(helperBundle.infoDictionary?["LSUIElement"] as? Bool == true)
        #expect(helperBundle.executableURL?.path == resolvedPath)
        #expect(BundledNativeMessagingHost.trustedHostPath(bundle: .main) == resolvedPath)
    }

    @Test
    func unsignedBuildCarriesDevIdentifiers() throws {
        #expect(Bundle.main.bundleIdentifier == "io.damao.realcoffee.dev")
        let appexURL = try #require(Bundle.main.builtInPlugInsURL)
            .appendingPathComponent("RealCoffeeAutoFill.appex", isDirectory: true)
        #expect(Bundle(url: appexURL)?.bundleIdentifier == "io.damao.realcoffee.dev.autofill")
        #expect(Bundle(for: TestBundleMarker.self).bundleIdentifier == "io.damao.realcoffee.dev.tests")
    }
}

private final class TestBundleMarker {}
