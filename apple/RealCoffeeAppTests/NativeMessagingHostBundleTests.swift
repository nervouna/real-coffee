import Foundation
import RealCoffeeKit
import Testing

@Suite
struct NativeMessagingHostBundleTests {
    @Test
    func appBundleEmbedsExecutableNativeMessagingHost() {
        let resolvedPath = NativeMessagingManifestInstaller.resolveBundledHostPath(bundle: .main)
        #expect(resolvedPath != nil)
        if let resolvedPath {
            #expect(FileManager.default.isExecutableFile(atPath: resolvedPath))
            #expect(resolvedPath.hasSuffix("RealCoffeeNativeMessagingHost"))
        }
    }
}
