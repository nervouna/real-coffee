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
            containerAccessibilityCheck: { _ in true },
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
    func fallsBackToApplicationSupportWhenContainerNotAccessible() throws {
        let groupDir = URL(fileURLWithPath: "/tmp/realcoffee-team-group-container", isDirectory: true)
        let appSupportDir = URL(fileURLWithPath: "/tmp/realcoffee-app-support", isDirectory: true)
        let teamGroup = "T7976FL2LP.io.damao.realcoffee"

        let fallbackPaths = try StoragePaths.resolve(
            appGroupIdentifier: teamGroup,
            entitledAppGroups: [teamGroup],
            groupContainerURLProvider: { identifier in
                identifier == teamGroup ? groupDir : nil
            },
            containerAccessibilityCheck: { _ in false },
            applicationSupportDirectoryProvider: { appSupportDir }
        )

        let expectedDir = appSupportDir.appendingPathComponent("RealCoffee", isDirectory: true)
        #expect(fallbackPaths.source == .applicationSupport)
        #expect(fallbackPaths.baseDirectory == expectedDir)
        #expect(fallbackPaths.databaseURL == expectedDir.appendingPathComponent("vault.db", isDirectory: false))

        let accessiblePaths = try StoragePaths.resolve(
            appGroupIdentifier: teamGroup,
            entitledAppGroups: [teamGroup],
            groupContainerURLProvider: { identifier in
                identifier == teamGroup ? groupDir : nil
            },
            containerAccessibilityCheck: { _ in true },
            applicationSupportDirectoryProvider: { appSupportDir }
        )

        #expect(accessiblePaths.source == .appGroup(identifier: teamGroup))
        #expect(accessiblePaths.baseDirectory == groupDir)
    }

    @Test
    func defaultContainerAccessibilityProbeDetectsWritableAndUnwritablePaths() throws {
        let fileManager = FileManager.default
        let tempRoot = fileManager.temporaryDirectory
            .appendingPathComponent("realcoffee-probe-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempRoot) }

        let writableDir = tempRoot.appendingPathComponent("writable-group", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("app-support", isDirectory: true)
        let teamGroup = "T7976FL2LP.io.damao.realcoffee"

        let writablePaths = try StoragePaths.resolve(
            appGroupIdentifier: teamGroup,
            entitledAppGroups: [teamGroup],
            groupContainerURLProvider: { _ in writableDir },
            applicationSupportDirectoryProvider: { appSupportDir }
        )
        #expect(writablePaths.source == .appGroup(identifier: teamGroup))
        #expect(writablePaths.baseDirectory == writableDir)
        let remainingFiles = try fileManager.contentsOfDirectory(atPath: writableDir.path)
        #expect(remainingFiles.isEmpty)

        let blockingFile = tempRoot.appendingPathComponent("blocking-file", isDirectory: false)
        try Data().write(to: blockingFile)
        let blockedByFilePaths = try StoragePaths.resolve(
            appGroupIdentifier: teamGroup,
            entitledAppGroups: [teamGroup],
            groupContainerURLProvider: { _ in blockingFile },
            applicationSupportDirectoryProvider: { appSupportDir }
        )
        #expect(blockedByFilePaths.source == .applicationSupport)

        if geteuid() != 0 {
            let readOnlyDir = tempRoot.appendingPathComponent("readonly-group", isDirectory: true)
            try fileManager.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)
            defer {
                try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            }

            let readOnlyPaths = try StoragePaths.resolve(
                appGroupIdentifier: teamGroup,
                entitledAppGroups: [teamGroup],
                groupContainerURLProvider: { _ in readOnlyDir },
                applicationSupportDirectoryProvider: { appSupportDir }
            )
            #expect(readOnlyPaths.source == .applicationSupport)
            #expect(readOnlyPaths.baseDirectory == appSupportDir.appendingPathComponent("RealCoffee", isDirectory: true))
        }
    }

    @Test
    func resolvesApplicationGroupPreferringTeamIdentifierPrefix() {
        let preferred = EntitlementInspector.resolveApplicationGroup(
            matchingSuffix: AppEnvironment.defaultAppGroupSuffix,
            entitledGroups: [
                "T7976FL2LP.io.damao.other",
                "group.io.damao.realcoffee",
                "T7976FL2LP.io.damao.realcoffee",
            ]
        )
        #expect(preferred == "T7976FL2LP.io.damao.realcoffee")

        let groupFallback = EntitlementInspector.resolveApplicationGroup(
            matchingSuffix: AppEnvironment.defaultAppGroupSuffix,
            entitledGroups: ["group.io.damao.realcoffee"]
        )
        #expect(groupFallback == "group.io.damao.realcoffee")

        let exactFallback = EntitlementInspector.resolveApplicationGroup(
            matchingSuffix: AppEnvironment.defaultAppGroupSuffix,
            entitledGroups: ["io.damao.realcoffee"]
        )
        #expect(exactFallback == "io.damao.realcoffee")

        let unrelated = EntitlementInspector.resolveApplicationGroup(
            matchingSuffix: AppEnvironment.defaultAppGroupSuffix,
            entitledGroups: ["T7976FL2LP.io.damao.other"]
        )
        #expect(unrelated == nil)

        let empty = EntitlementInspector.resolveApplicationGroup(
            matchingSuffix: AppEnvironment.defaultAppGroupSuffix,
            entitledGroups: []
        )
        #expect(empty == nil)
    }

    @Test
    func resolvesKeychainAccessGroupWithTeamIdentifierPrefix() {
        let resolved = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: [
                "T7976FL2LP.io.damao.other",
                "T7976FL2LP.io.damao.realcoffee.shared",
            ]
        )
        #expect(resolved == "T7976FL2LP.io.damao.realcoffee.shared")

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
        let suiteName = "io.damao.realcoffee.envtest.\(UUID().uuidString)"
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
            containerAccessibilityCheck: { _ in true },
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

        let suiteName = "io.damao.realcoffee.ios.envtest.\(UUID().uuidString)"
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
