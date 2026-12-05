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

    @Test
    func defaultDeviceNameMatchesActivePlatform() {
        #if os(iOS)
        #expect(AppEnvironment.defaultDeviceName == "Real Coffee iOS")
        #elseif os(macOS)
        #expect(AppEnvironment.defaultDeviceName == "Real Coffee macOS")
        #endif
    }

    @Test
    func sharedUserDefaultsResolvesSuiteWhenEntitledAndFallsBackToStandard() {
        let suiteName = "com.nervouna.realcoffee.envtest.\(UUID().uuidString)"
        let expectedSuiteDefaults = UserDefaults(suiteName: suiteName)!
        defer { expectedSuiteDefaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            appGroupIdentifier: suiteName,
            storagePaths: StoragePaths(
                baseDirectory: URL(fileURLWithPath: "/tmp/realcoffee-env-test", isDirectory: true),
                source: .custom
            )
        )

        let resolvedEntitled = env.sharedUserDefaults(entitledAppGroups: [suiteName])
        resolvedEntitled.set("suiteValue", forKey: "testKey")
        #expect(expectedSuiteDefaults.string(forKey: "testKey") == "suiteValue")

        let resolvedUnentitled = env.sharedUserDefaults(
            entitledAppGroups: [],
            groupContainerURLProvider: { _ in nil }
        )
        #expect(resolvedUnentitled === UserDefaults.standard)
    }

    #if os(iOS)
    @Test
    func iosResolvesAppGroupViaContainerURLWithoutSecTask() throws {
        let groupDir = URL(fileURLWithPath: "/tmp/realcoffee-ios-group", isDirectory: true)
        let appSupportDir = URL(fileURLWithPath: "/tmp/realcoffee-ios-appsupport", isDirectory: true)

        let entitledPaths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: nil,
            groupContainerURLProvider: { identifier in
                identifier == AppEnvironment.defaultAppGroupIdentifier ? groupDir : nil
            },
            applicationSupportDirectoryProvider: { appSupportDir }
        )
        #expect(entitledPaths.source == .appGroup(identifier: AppEnvironment.defaultAppGroupIdentifier))
        #expect(entitledPaths.baseDirectory == groupDir)

        let fallbackPaths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: nil,
            groupContainerURLProvider: { _ in nil },
            applicationSupportDirectoryProvider: { appSupportDir }
        )
        #expect(fallbackPaths.source == .applicationSupport)
        #expect(fallbackPaths.baseDirectory == appSupportDir.appendingPathComponent("RealCoffee", isDirectory: true))

        let suiteName = "com.nervouna.realcoffee.ios.envtest.\(UUID().uuidString)"
        let suiteDefaults = UserDefaults(suiteName: suiteName)!
        defer { suiteDefaults.removePersistentDomain(forName: suiteName) }

        let env = AppEnvironment(
            appGroupIdentifier: suiteName,
            storagePaths: entitledPaths
        )
        let resolvedWithContainer = env.sharedUserDefaults(
            entitledAppGroups: nil,
            groupContainerURLProvider: { identifier in
                identifier == suiteName ? groupDir : nil
            },
            userDefaultsFactory: { _ in suiteDefaults }
        )
        #expect(resolvedWithContainer === suiteDefaults)

        let resolvedWithoutContainer = env.sharedUserDefaults(
            entitledAppGroups: nil,
            groupContainerURLProvider: { _ in nil },
            userDefaultsFactory: { _ in suiteDefaults }
        )
        #expect(resolvedWithoutContainer === UserDefaults.standard)
    }
    #endif
}
