import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct AppEnvironmentTests {
    @Test
    func resolvesAppGroupDirectoryWhenEntitledAndContainerAvailable() throws {
        let groupDir = URL(fileURLWithPath: "/tmp/realcoffee-group-container", isDirectory: true)
        let appSupportDir = URL(fileURLWithPath: "/tmp/realcoffee-app-support", isDirectory: true)

        let paths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: [AppEnvironment.defaultAppGroupIdentifier],
            groupContainerURLProvider: { identifier in
                identifier == AppEnvironment.defaultAppGroupIdentifier ? groupDir : nil
            },
            applicationSupportDirectoryProvider: { appSupportDir }
        )

        #expect(paths.source == .appGroup(identifier: AppEnvironment.defaultAppGroupIdentifier))
        #expect(paths.baseDirectory == groupDir)
        #expect(paths.databaseURL == groupDir.appendingPathComponent("vault.db", isDirectory: false))
    }

    @Test
    func fallsBackToApplicationSupportWhenUnsignedOrMissingEntitlement() throws {
        let groupDir = URL(fileURLWithPath: "/tmp/realcoffee-group-container", isDirectory: true)
        let appSupportDir = URL(fileURLWithPath: "/tmp/realcoffee-app-support", isDirectory: true)

        let paths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: [],
            groupContainerURLProvider: { _ in groupDir },
            applicationSupportDirectoryProvider: { appSupportDir }
        )

        let expectedDir = appSupportDir.appendingPathComponent("RealCoffee", isDirectory: true)
        #expect(paths.source == .applicationSupport)
        #expect(paths.baseDirectory == expectedDir)
        #expect(paths.databaseURL == expectedDir.appendingPathComponent("vault.db", isDirectory: false))
    }

    @Test
    func fallsBackToApplicationSupportWhenContainerUnavailable() throws {
        let appSupportDir = URL(fileURLWithPath: "/tmp/realcoffee-app-support", isDirectory: true)

        let paths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: [AppEnvironment.defaultAppGroupIdentifier],
            groupContainerURLProvider: { _ in nil },
            applicationSupportDirectoryProvider: { appSupportDir }
        )

        let expectedDir = appSupportDir.appendingPathComponent("RealCoffee", isDirectory: true)
        #expect(paths.source == .applicationSupport)
        #expect(paths.baseDirectory == expectedDir)
        #expect(paths.databaseURL == expectedDir.appendingPathComponent("vault.db", isDirectory: false))
    }

    @Test
    func resolvesKeychainAccessGroupWithTeamIdentifierPrefix() {
        let resolved = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: [
                "T7976FL2LP.com.nervouna.other",
                "T7976FL2LP.com.nervouna.realcoffee.shared",
            ]
        )
        #expect(resolved == "T7976FL2LP.com.nervouna.realcoffee.shared")

        let missing = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: []
        )
        #expect(missing == nil)
    }
}
