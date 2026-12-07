import Foundation
import RealCoffeeKit

enum BundledNativeMessagingHost {
    private static let canonicalRoot = "io.damao.realcoffee"
    private static let unsignedRoot = "io.damao.realcoffee.dev"
    private static let helperSuffix = ".native-messaging-host"
    private static let helperBundlePath = "Contents/Helpers/RealCoffeeNativeMessagingHost.app"
    private static let helperExecutablePath = "Contents/MacOS/RealCoffeeNativeMessagingHost"

    static func trustedHostPath(bundle: Bundle = .main) -> String? {
        let helperURL = bundle.bundleURL.appendingPathComponent(helperBundlePath, isDirectory: true)
        let hostPath = helperURL.appendingPathComponent(helperExecutablePath, isDirectory: false).path
        guard let expectedIdentifier = expectedHelperIdentifier(appIdentifier: bundle.bundleIdentifier),
              Bundle(url: helperURL)?.bundleIdentifier == expectedIdentifier,
              NativeMessagingManifestInstaller.resolveBundledHostPath(bundle: bundle) == hostPath
        else {
            return nil
        }
        return hostPath
    }

    @discardableResult
    static func migrateInstalledManifests(
        bundle: Bundle = .main,
        applicationSupportDirectory: URL? = nil
    ) -> [URL] {
        guard let hostPath = trustedHostPath(bundle: bundle) else {
            return []
        }
        return (try? NativeMessagingManifestInstaller.migrateInstalledManifests(
            hostExecutablePath: hostPath,
            applicationSupportDirectory: applicationSupportDirectory
        )) ?? []
    }

    private static func expectedHelperIdentifier(appIdentifier: String?) -> String? {
        switch appIdentifier {
        case canonicalRoot:
            return canonicalRoot + helperSuffix
        case unsignedRoot:
            return unsignedRoot + helperSuffix
        default:
            return nil
        }
    }
}
