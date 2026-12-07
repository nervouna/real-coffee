import Foundation
import Testing
import RealCoffeeKit
@testable import RealCoffee

struct LaunchManifestMigrationTests {
    private func migrationRan(under policy: StorageFallbackPolicy) -> Bool {
        var ran = false
        LaunchManifestMigration.run(policy: policy) { ran = true }
        return ran
    }

    @Test func signedPolicyRunsTheMigration() {
        #expect(migrationRan(under: .forbidden))
    }

    @Test func unsignedPolicySkipsTheMigration() {
        #expect(!migrationRan(under: .allowed))
    }
}
