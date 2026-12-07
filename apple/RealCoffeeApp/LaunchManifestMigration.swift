import Foundation
import RealCoffeeKit

enum LaunchManifestMigration {
    static func run(
        policy: StorageFallbackPolicy,
        migrate: () -> Void
    ) {
        guard policy == .forbidden else {
            return
        }
        migrate()
    }
}
