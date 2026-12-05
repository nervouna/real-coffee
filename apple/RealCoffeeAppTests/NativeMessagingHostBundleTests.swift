import Foundation
import RealCoffeeKit
import Testing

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
        #expect(helperBundle.bundleIdentifier == "io.damao.realcoffee.native-messaging-host")
        #expect(helperBundle.infoDictionary?["CFBundlePackageType"] as? String == "APPL")
        #expect(helperBundle.infoDictionary?["LSUIElement"] as? Bool == true)
        #expect(helperBundle.executableURL?.path == resolvedPath)
    }
}
