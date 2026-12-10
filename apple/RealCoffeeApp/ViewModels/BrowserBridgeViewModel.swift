import AppKit
import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class BrowserBridgeViewModel {
    let extensionId = NativeMessagingManifestInstaller.fixedExtensionId
    var statusMessage: String?
    var errorMessage: String?
    private(set) var installedBrowsers: [NativeMessagingBrowser] = []

    let supportedBrowserNames = NativeMessagingBrowser.supported.map(\.displayName).joined(separator: ", ")
    let hostBinaryPath: String?
    let extensionFolder: URL?
    private let applicationSupportDirectory: URL?

    var extensionFolderPath: String {
        extensionFolder?.path ?? "Unavailable"
    }

    var extensionFolderExists: Bool {
        guard let extensionFolder else {
            return false
        }
        return FileManager.default.fileExists(atPath: extensionFolder.path)
    }

    init(
        hostBinaryPath: String? = BundledNativeMessagingHost.trustedHostPath(),
        applicationSupportDirectory: URL? = nil,
        extensionFolder: URL? = ExtensionFolder.defaultTarget()
    ) {
        self.hostBinaryPath = hostBinaryPath
        self.extensionFolder = extensionFolder
        self.applicationSupportDirectory = applicationSupportDirectory
        refreshStatus()
    }

    func refreshStatus() {
        installedBrowsers = (try? NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: applicationSupportDirectory
        )) ?? []
    }

    func revealExtensionFolder() {
        guard let extensionFolder, extensionFolderExists else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([extensionFolder])
    }

    func installManifest() {
        statusMessage = nil
        errorMessage = nil

        guard let hostBinaryPath, !hostBinaryPath.isEmpty else {
            errorMessage = "Bundled RealCoffeeNativeMessagingHost helper was not found."
            return
        }

        do {
            let results = try NativeMessagingManifestInstaller.installManifest(
                extensionId: extensionId,
                hostExecutablePath: hostBinaryPath,
                applicationSupportDirectory: applicationSupportDirectory
            )
            refreshStatus()
            let names = results.map(\.browser.displayName).joined(separator: ", ")
            statusMessage = "Installed host manifest for \(names)."
        } catch {
            errorMessage = "Failed to install host manifest."
        }
    }

    func removeManifest() {
        statusMessage = nil
        errorMessage = nil

        do {
            let removed = try NativeMessagingManifestInstaller.removeManifests(
                applicationSupportDirectory: applicationSupportDirectory
            )
            refreshStatus()
            if removed.isEmpty {
                statusMessage = "No host manifests were installed."
            } else {
                statusMessage = "Removed \(removed.count) host manifest(s)."
            }
        } catch {
            errorMessage = "Failed to remove host manifest."
        }
    }
}
