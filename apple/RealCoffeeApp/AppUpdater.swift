import Foundation
import Observation
import Sparkle

enum UpdaterStartPolicy {
    static let canonicalBundleIdentifier = "io.damao.realcoffee"

    static func shouldStart(bundleIdentifier: String?, isXCTestHost: Bool) -> Bool {
        !isXCTestHost && bundleIdentifier == canonicalBundleIdentifier
    }

    static func shouldStartForCurrentProcess() -> Bool {
        shouldStart(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            isXCTestHost: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        )
    }
}

final class PrereleaseUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        ["prerelease"]
    }
}

@MainActor
@Observable
final class AppUpdater {
    private(set) var canCheckForUpdates = false
    @ObservationIgnored private let delegate: PrereleaseUpdaterDelegate?
    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observation: NSKeyValueObservation?

    init(shouldStart: Bool = UpdaterStartPolicy.shouldStartForCurrentProcess()) {
        guard shouldStart else {
            delegate = nil
            controller = nil
            return
        }
        let delegate = PrereleaseUpdaterDelegate()
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
        self.delegate = delegate
        self.controller = controller
        canCheckForUpdates = controller.updater.canCheckForUpdates
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] _, change in
            let value = change.newValue ?? false
            Task { @MainActor in
                self?.canCheckForUpdates = value
            }
        }
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
