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
            storageFallback: .allowed,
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
            storageFallback: .allowed,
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
            storageFallback: .allowed,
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
            storageFallback: .allowed,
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
            storageFallback: .allowed,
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
            storageFallback: .allowed,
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
                storageFallback: .allowed,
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
    func sharedUserDefaultsResolvesSuiteWhenEntitledAndFallsBackToStandard() throws {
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

        let resolvedEntitled = try env.sharedUserDefaults(entitledAppGroups: [suiteName])
        resolvedEntitled.set("suiteValue", forKey: "testKey")
        #expect(expectedSuiteDefaults.string(forKey: "testKey") == "suiteValue")

        let resolvedUnentitled = try env.sharedUserDefaults(
            entitledAppGroups: [],
            groupContainerURLProvider: { _ in nil },
            storageFallback: .allowed
        )
        #expect(resolvedUnentitled === UserDefaults.standard)
        #expect(throws: EnvironmentConfigurationError.sharedDefaultsUnavailable(identifier: suiteName)) {
            try env.sharedUserDefaults(
                entitledAppGroups: [],
                groupContainerURLProvider: { _ in nil }
            )
        }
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
            storageFallback: .allowed,
            applicationSupportDirectoryProvider: { appSupportDir }
        )
        #expect(entitledPaths.source == .appGroup(identifier: AppEnvironment.defaultAppGroupIdentifier))
        #expect(entitledPaths.baseDirectory == groupDir)

        let fallbackPaths = try StoragePaths.resolve(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            entitledAppGroups: nil,
            groupContainerURLProvider: { _ in nil },
            storageFallback: .allowed,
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
        let resolvedWithContainer = try env.sharedUserDefaults(
            entitledAppGroups: nil,
            groupContainerURLProvider: { identifier in
                identifier == suiteName ? groupDir : nil
            },
            userDefaultsFactory: { _ in suiteDefaults }
        )
        #expect(resolvedWithContainer === suiteDefaults)

        let resolvedWithoutContainer = try env.sharedUserDefaults(
            entitledAppGroups: nil,
            groupContainerURLProvider: { _ in nil },
            userDefaultsFactory: { _ in suiteDefaults },
            storageFallback: .allowed
        )
        #expect(resolvedWithoutContainer === UserDefaults.standard)
    }

    @Test
    func iosResolvesKeychainAccessGroupFromRCAppIdentifierPrefix() {
        let withTrailingDot = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: ["RCAppIdentifierPrefix": "T7976FL2LP."]
        )
        #expect(withTrailingDot == "T7976FL2LP.io.damao.realcoffee.shared")

        let withoutTrailingDot = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: ["RCAppIdentifierPrefix": "T7976FL2LP"]
        )
        #expect(withoutTrailingDot == "T7976FL2LP.io.damao.realcoffee.shared")

        let unresolvedPlaceholder = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: ["RCAppIdentifierPrefix": "$(AppIdentifierPrefix)"]
        )
        #expect(unresolvedPlaceholder == nil)

        let emptyPrefix = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: ["RCAppIdentifierPrefix": "   "]
        )
        #expect(emptyPrefix == nil)

        let missingKey = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: [:]
        )
        #expect(missingKey == nil)

        let nilInfoDictionary = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: nil,
            infoDictionary: nil
        )
        #expect(nilInfoDictionary == nil)

        let explicitGroupsOverride = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: AppEnvironment.defaultKeychainAccessGroupSuffix,
            entitledGroups: ["EXPLICIT12.io.damao.realcoffee.shared"],
            infoDictionary: ["RCAppIdentifierPrefix": "T7976FL2LP."]
        )
        #expect(explicitGroupsOverride == "EXPLICIT12.io.damao.realcoffee.shared")
    }
    #endif

    #if os(macOS)
    @Test
    func autoFillInfoPlistsAndContainingAppEntitlementsAreValid() throws {
        let appleDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let autoFillPlistPaths = [
            "RealCoffeeAutoFill/Info.plist",
            "RealCoffeeiOSAutoFill/Info.plist",
        ]
        for relativePath in autoFillPlistPaths {
            let plistURL = appleDirectory.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: plistURL)
            let plist = try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            let nsExtension = try #require(plist["NSExtension"] as? [String: Any])
            let attributes = try #require(nsExtension["NSExtensionAttributes"] as? [String: Any])
            let capabilities = try #require(
                attributes["ASCredentialProviderExtensionCapabilities"] as? [String: Any]
            )
            #expect(capabilities["ProvidesPasswords"] as? Bool == true)
            #expect(capabilities["ProvidesPasskeys"] as? Bool == true)
            #expect(capabilities["ShowsConfigurationUI"] == nil)
            #expect(attributes["ASCredentialProviderExtensionShowsConfigurationUI"] as? Bool == false)
        }

        let iosPlistURL = appleDirectory.appendingPathComponent("RealCoffeeiOSAutoFill/Info.plist")
        let iosPlistData = try Data(contentsOf: iosPlistURL)
        let iosPlist = try #require(
            PropertyListSerialization.propertyList(from: iosPlistData, format: nil) as? [String: Any]
        )
        #expect(iosPlist["RCAppIdentifierPrefix"] as? String == "$(AppIdentifierPrefix)")

        let entitlementPaths = [
            "RealCoffeeApp/RealCoffee.entitlements",
            "RealCoffeeiOS/RealCoffeeiOS.entitlements",
        ]
        for relativePath in entitlementPaths {
            let entitlementURL = appleDirectory.appendingPathComponent(relativePath)
            let data = try Data(contentsOf: entitlementURL)
            let entitlements = try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            #expect(
                entitlements["com.apple.developer.authentication-services.autofill-credential-provider"] as? Bool == true
            )
        }
    }
    #endif
}
