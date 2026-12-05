import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct BrowserBridgeViewModelTests {
    @Test
    @MainActor
    func persistsExtensionIdAndInstallsRemovesInTempDirectory() throws {
        let suiteName = "io.damao.realcoffee.bridgetests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempAppSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-bridge-ui-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAppSupport) }

        let hostPath = "/tmp/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"
        let viewModel = BrowserBridgeViewModel(
            userDefaults: defaults,
            hostBinaryPath: hostPath,
            applicationSupportDirectory: tempAppSupport
        )

        viewModel.extensionId = "invalid"
        viewModel.installManifest()
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.installedBrowsers.isEmpty)

        let validId = "aaaabbbbccccddddeeeeffffgggghhhh"
        viewModel.extensionId = "  \(validId)  "
        viewModel.installManifest()
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.statusMessage != nil)
        #expect(viewModel.installedBrowsers.count == NativeMessagingBrowser.allCases.count)

        let reloaded = BrowserBridgeViewModel(
            userDefaults: defaults,
            hostBinaryPath: hostPath,
            applicationSupportDirectory: tempAppSupport
        )
        #expect(reloaded.extensionId == validId)
        #expect(reloaded.installedBrowsers.count == NativeMessagingBrowser.allCases.count)

        reloaded.removeManifest()
        #expect(reloaded.errorMessage == nil)
        #expect(reloaded.installedBrowsers.isEmpty)
    }
}
