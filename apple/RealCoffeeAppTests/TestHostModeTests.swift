import AppKit
import Foundation
import RealCoffeeKit
import Testing
@testable import RealCoffee

@Suite
struct TestHostModeTests {
    @Test
    @MainActor
    func hostedAppStartsOnTheTestHostEnvironment() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        var hostStore: VaultStore?
        while hostStore == nil, ContinuousClock.now < deadline {
            hostStore = AppDelegate.running?.lifecycleCoordinator?.store
            if hostStore == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        let store = try #require(hostStore, "the test host never handed its store to the lifecycle coordinator")

        #expect(store.environment.keychainService == "io.damao.realcoffee.testhost")
        let base = store.environment.storagePaths.baseDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        #expect(base.hasPrefix(temp + "/"))
    }
}
