import AppIntents
import Foundation
import RealCoffeeKit

struct SyncVaultIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Vault"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let live = SharedLiveVaultStore.live
        guard live.configurationFailure == nil else {
            throw SyncVaultFailure.failed
        }
        let outcome = try await SyncVaultRunner.run(live.store)
        return .result(dialog: IntentDialog(outcome.message))
    }
}

struct RealCoffeeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncVaultIntent(),
            phrases: ["Sync \(.applicationName)"],
            shortTitle: "Sync Vault",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
