import Testing
@testable import RealCoffee

@Suite
struct UpdaterStartPolicyTests {
    @Test
    func canonicalIdentifierOutsideXCTestStarts() {
        #expect(UpdaterStartPolicy.shouldStart(bundleIdentifier: "io.damao.realcoffee", isXCTestHost: false))
    }

    @Test
    func unsignedDevIdentifierDoesNotStart() {
        #expect(!UpdaterStartPolicy.shouldStart(bundleIdentifier: "io.damao.realcoffee.dev", isXCTestHost: false))
    }

    @Test
    func canonicalIdentifierUnderXCTestDoesNotStart() {
        #expect(!UpdaterStartPolicy.shouldStart(bundleIdentifier: "io.damao.realcoffee", isXCTestHost: true))
    }

    @Test
    func missingIdentifierDoesNotStart() {
        #expect(!UpdaterStartPolicy.shouldStart(bundleIdentifier: nil, isXCTestHost: false))
    }

    @Test
    func otherIdentifiersDoNotStart() {
        for identifier in ["", "io.damao.realcoffee.tests", "io.damao.realcoffee.autofill", "IO.DAMAO.REALCOFFEE", "io.damao.realcoffee "] {
            #expect(!UpdaterStartPolicy.shouldStart(bundleIdentifier: identifier, isXCTestHost: false))
        }
    }

    @Test
    @MainActor
    func updaterDeclinedByPolicyHasNoController() {
        let updater = AppUpdater(shouldStart: false)
        #expect(!updater.canCheckForUpdates)
        updater.checkForUpdates()
        #expect(!updater.canCheckForUpdates)
    }

    @Test
    @MainActor
    func hostedTestProcessNeverStartsTheUpdater() {
        #expect(!UpdaterStartPolicy.shouldStartForCurrentProcess())
    }
}
