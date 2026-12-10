import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct BrowserBridgeViewModelTests {
    private static let hostPath =
        "/tmp/RealCoffee.app/Contents/Helpers/RealCoffeeNativeMessagingHost.app/Contents/MacOS/RealCoffeeNativeMessagingHost"

    @Test
    @MainActor
    func showsTheFixedIdAndInstallsItsOriginThenRemoves() throws {
        let tempAppSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-bridge-ui-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempAppSupport) }

        let viewModel = BrowserBridgeViewModel(
            hostBinaryPath: Self.hostPath,
            applicationSupportDirectory: tempAppSupport
        )
        #expect(viewModel.extensionId == "docnifcdoocmdlcjdkplndedljbedjfo")
        #expect(viewModel.installedBrowsers.isEmpty)

        viewModel.installManifest()
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.statusMessage != nil)
        #expect(viewModel.installedBrowsers == NativeMessagingBrowser.supported)

        let chromeURL = try NativeMessagingManifestInstaller.manifestURL(
            for: .chrome,
            applicationSupportDirectory: tempAppSupport
        )
        let installed = try JSONDecoder().decode(
            NativeMessagingHostManifest.self,
            from: Data(contentsOf: chromeURL)
        )
        #expect(installed.allowedOrigins == ["chrome-extension://docnifcdoocmdlcjdkplndedljbedjfo/"])

        viewModel.removeManifest()
        #expect(viewModel.errorMessage == nil)
        #expect(viewModel.installedBrowsers.isEmpty)
    }

    @Test
    @MainActor
    func installWithoutABundledHelperReportsAnError() {
        let tempAppSupport = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-bridge-ui-\(UUID().uuidString)", isDirectory: true)
        let viewModel = BrowserBridgeViewModel(hostBinaryPath: nil, applicationSupportDirectory: tempAppSupport)
        viewModel.installManifest()
        #expect(viewModel.errorMessage != nil)
        #expect(viewModel.statusMessage == nil)
    }
}
