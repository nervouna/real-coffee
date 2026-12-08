import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class BrowserBridgeViewModel {
    var extensionId: String {
        didSet {
            userDefaults?.set(extensionId, forKey: NativeMessagingManifestInstaller.extensionIdDefaultsKey)
            if !trimmedExtensionId.isEmpty {
                installWasAttemptedWithEmptyId = false
            }
        }
    }

    var statusMessage: String?
    var errorMessage: String?
    private(set) var installedBrowsers: [NativeMessagingBrowser] = []
    private var installWasAttemptedWithEmptyId = false

    let supportedBrowserNames = NativeMessagingBrowser.supported.map(\.displayName).joined(separator: ", ")
    let hostBinaryPath: String?
    private let userDefaults: UserDefaults?
    private let applicationSupportDirectory: URL?

    init(
        userDefaults: UserDefaults? = nil,
        hostBinaryPath: String? = BundledNativeMessagingHost.trustedHostPath(),
        applicationSupportDirectory: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self.hostBinaryPath = hostBinaryPath
        self.applicationSupportDirectory = applicationSupportDirectory
        self.extensionId = userDefaults?.string(forKey: NativeMessagingManifestInstaller.extensionIdDefaultsKey) ?? ""
        refreshStatus()
    }

    var trimmedExtensionId: String {
        extensionId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isExtensionIdValid: Bool {
        NativeMessagingManifestInstaller.isValidExtensionId(trimmedExtensionId)
    }

    var idValidationMessage: String? {
        if !trimmedExtensionId.isEmpty && !isExtensionIdValid {
            return "Chrome extension IDs must be 32 lowercase characters from a-p."
        }
        if trimmedExtensionId.isEmpty && installWasAttemptedWithEmptyId {
            return "Enter a valid 32-character Chrome extension ID using letters a-p."
        }
        return nil
    }

    func refreshStatus() {
        installedBrowsers = (try? NativeMessagingManifestInstaller.installedBrowsers(
            applicationSupportDirectory: applicationSupportDirectory
        )) ?? []
    }

    func installManifest() {
        statusMessage = nil
        errorMessage = nil

        let candidateId = trimmedExtensionId
        installWasAttemptedWithEmptyId = candidateId.isEmpty

        guard NativeMessagingManifestInstaller.isValidExtensionId(candidateId) else {
            return
        }

        guard let hostBinaryPath, !hostBinaryPath.isEmpty else {
            errorMessage = "Bundled RealCoffeeNativeMessagingHost helper was not found."
            return
        }

        do {
            let results = try NativeMessagingManifestInstaller.installManifest(
                extensionId: candidateId,
                hostExecutablePath: hostBinaryPath,
                applicationSupportDirectory: applicationSupportDirectory
            )
            extensionId = candidateId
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
