import Foundation
import Testing
@testable import RealCoffeeKit

@Suite
struct LoudFailureTests {
    private let teamGroup = "T7976FL2LP.io.damao.realcoffee"
    private let keychainGroup = "T7976FL2LP.io.damao.realcoffee.shared"

    private func makeScratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-loud-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test
    func resolveThrowsWhenAppGroupMissingAndFallbackForbidden() {
        let appSupport = URL(fileURLWithPath: "/tmp/realcoffee-loud-appsupport", isDirectory: true)
        let container = URL(fileURLWithPath: "/tmp/realcoffee-loud-container", isDirectory: true)
        let expected = EnvironmentConfigurationError.appGroupContainerUnavailable(identifier: teamGroup)

        #expect(throws: expected) {
            try StoragePaths.resolve(
                appGroupIdentifier: teamGroup,
                entitledAppGroups: [],
                groupContainerURLProvider: { _ in container },
                applicationSupportDirectoryProvider: { appSupport }
            )
        }
        #expect(throws: expected) {
            try StoragePaths.resolve(
                appGroupIdentifier: teamGroup,
                entitledAppGroups: [teamGroup],
                groupContainerURLProvider: { _ in nil },
                applicationSupportDirectoryProvider: { appSupport }
            )
        }
        #expect(throws: expected) {
            try StoragePaths.resolve(
                appGroupIdentifier: teamGroup,
                entitledAppGroups: [teamGroup],
                groupContainerURLProvider: { _ in container },
                containerAccessibilityCheck: { _ in false },
                applicationSupportDirectoryProvider: { appSupport }
            )
        }
    }

    @Test
    func liveEnvironmentThrowsWithoutAppGroupEntitlementUnlessFallbackAllowed() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let appSupport = scratch.appendingPathComponent("support", isDirectory: true)

        #expect(throws: EnvironmentConfigurationError.appGroupContainerUnavailable(
            identifier: AppEnvironment.defaultAppGroupIdentifier
        )) {
            try AppEnvironment.live(
                appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
                entitledAppGroups: [],
                entitledKeychainGroups: [keychainGroup],
                groupContainerURLProvider: { _ in nil },
                applicationSupportDirectoryProvider: { appSupport }
            )
        }

        let environment = try AppEnvironment.live(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            storageFallback: .allowed,
            entitledAppGroups: [],
            entitledKeychainGroups: [],
            groupContainerURLProvider: { _ in nil },
            applicationSupportDirectoryProvider: { appSupport }
        )
        #expect(environment.storagePaths.source == .applicationSupport)
        #expect(environment.keychainAccessGroup == nil)
    }

    @Test
    func liveEnvironmentThrowsWhenSharedKeychainGroupMissing() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "io.damao.realcoffee.loud.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        #expect(throws: EnvironmentConfigurationError.keychainAccessGroupUnavailable) {
            try AppEnvironment.live(
                appGroupIdentifier: suite,
                entitledAppGroups: [suite],
                entitledKeychainGroups: [],
                groupContainerURLProvider: { _ in scratch },
                applicationSupportDirectoryProvider: { scratch },
                infoDictionary: [:]
            )
        }
    }

    @Test
    func liveEnvironmentSucceedsWhenSignedConfigurationIsComplete() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "io.damao.realcoffee.loud.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let environment = try AppEnvironment.live(
            appGroupIdentifier: suite,
            entitledAppGroups: [suite],
            entitledKeychainGroups: [keychainGroup],
            groupContainerURLProvider: { _ in scratch },
            applicationSupportDirectoryProvider: { scratch },
            infoDictionary: [:]
        )
        #expect(environment.storagePaths.source == .appGroup(identifier: suite))
        #expect(environment.keychainAccessGroup == keychainGroup)
    }

    @Test
    func liveEnvironmentMigratesLegacyApplicationSupportStoreIntoAppGroup() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "io.damao.realcoffee.loud.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let support = scratch.appendingPathComponent("support", isDirectory: true)
        let legacy = support.appendingPathComponent("RealCoffee", isDirectory: true)
        let container = scratch.appendingPathComponent("container", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        try writeSQLiteFixture(at: legacy.appendingPathComponent("vault.db"), rows: ["vault-bytes"])

        let environment = try AppEnvironment.live(
            appGroupIdentifier: suite,
            entitledAppGroups: [suite],
            entitledKeychainGroups: [keychainGroup],
            groupContainerURLProvider: { _ in container },
            applicationSupportDirectoryProvider: { support },
            infoDictionary: [:],
            legacyDefaults: []
        )

        #expect(try readRows(from: environment.storagePaths.databaseURL) == ["vault-bytes"])
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vault.db").path))
        #expect(environment.legacyStorageDirectories == [legacy])
    }

    @Test
    func liveEnvironmentPrefersTheOldGroupContainerOverApplicationSupportAndMigratesPreferences() throws {
        let scratch = try makeScratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let suite = "io.damao.realcoffee.loud.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let legacySuite = "io.damao.realcoffee.legacy.\(UUID().uuidString)"
        let legacyDefaults = try #require(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        legacyDefaults.set(120.0, forKey: "realcoffee.idleAutoLockTimeoutSeconds")
        legacyDefaults.set("keep", forKey: "other.key")

        let support = scratch.appendingPathComponent("support", isDirectory: true)
        let supportStore = support.appendingPathComponent("RealCoffee", isDirectory: true)
        let oldGroup = scratch.appendingPathComponent("old-group", isDirectory: true)
        let newGroup = scratch.appendingPathComponent("new-group", isDirectory: true)
        for directory in [supportStore, oldGroup, newGroup] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try writeSQLiteFixture(at: supportStore.appendingPathComponent("vault.db"), rows: ["support"])
        try writeSQLiteFixture(at: oldGroup.appendingPathComponent("vault.db"), rows: ["old-group"])

        let environment = try AppEnvironment.live(
            appGroupIdentifier: suite,
            entitledAppGroups: [suite, AppEnvironment.defaultAppGroupIdentifier],
            entitledKeychainGroups: [keychainGroup],
            groupContainerURLProvider: { $0 == suite ? newGroup : oldGroup },
            applicationSupportDirectoryProvider: { support },
            infoDictionary: [:],
            legacyDefaults: [legacyDefaults]
        )

        #expect(try readRows(from: environment.storagePaths.databaseURL) == ["old-group"])
        let shared = try environment.sharedUserDefaults(entitledAppGroups: [suite])
        #expect(shared.double(forKey: "realcoffee.idleAutoLockTimeoutSeconds") == 120.0)
        #expect(shared.object(forKey: "other.key") == nil)
    }

    @Test
    func preferenceMigrationNeverOverwritesAndRunsOnce() throws {
        let legacyName = "io.damao.realcoffee.legacy.\(UUID().uuidString)"
        let destinationName = "io.damao.realcoffee.dest.\(UUID().uuidString)"
        let legacy = try #require(UserDefaults(suiteName: legacyName))
        let destination = try #require(UserDefaults(suiteName: destinationName))
        defer {
            legacy.removePersistentDomain(forName: legacyName)
            destination.removePersistentDomain(forName: destinationName)
        }
        legacy.set(true, forKey: "realcoffee.autoCopyTotp")
        legacy.set(60.0, forKey: "realcoffee.idleAutoLockTimeoutSeconds")
        destination.set(900.0, forKey: "realcoffee.idleAutoLockTimeoutSeconds")

        #expect(LegacyPreferenceMigration.migrate(from: [legacy], to: destination) == 1)
        #expect(destination.bool(forKey: "realcoffee.autoCopyTotp"))
        #expect(destination.double(forKey: "realcoffee.idleAutoLockTimeoutSeconds") == 900.0)

        legacy.set("late", forKey: "realcoffee.late")
        #expect(LegacyPreferenceMigration.migrate(from: [legacy], to: destination) == 0)
        #expect(destination.object(forKey: "realcoffee.late") == nil)
    }

    @Test
    func storageFallbackPolicyIsForbiddenUnlessBundleOptsIn() {
        #expect(StorageFallbackPolicy.resolve(infoDictionary: nil) == .forbidden)
        #expect(StorageFallbackPolicy.resolve(infoDictionary: [:]) == .forbidden)
        #expect(StorageFallbackPolicy.resolve(infoDictionary: ["RCAllowStorageFallback": ""]) == .forbidden)
        #expect(StorageFallbackPolicy.resolve(infoDictionary: ["RCAllowStorageFallback": "NO"]) == .forbidden)
        #expect(StorageFallbackPolicy.resolve(infoDictionary: ["RCAllowStorageFallback": "YES"]) == .allowed)
    }

    @Test
    @MainActor
    func unavailableStoreReportsConfigurationFailureAndIsInert() async throws {
        var requestedNamespaces: [String] = []
        let live = VaultStore.liveOrUnavailable(storageFallback: .forbidden) { namespace in
            requestedNamespaces.append(namespace)
            return InProcessCrossProcessNotifier()
        }
        let failure = try #require(live.configurationFailure)
        #expect(failure.contains("signed build"))
        #expect(live.store.status == .signedOut)
        #expect(live.store.environment.storagePaths.source == .custom)
        #expect(requestedNamespaces.isEmpty)
    }

    #if os(macOS)
    @Test
    func onlyUnsignedBuildSettingEnablesStorageFallbackInEveryBundle() throws {
        let appleDirectory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let plistPaths = [
            "RealCoffeeApp/Info.plist",
            "RealCoffeeAutoFill/Info.plist",
            "RealCoffeeNativeMessagingHost/Info.plist",
            "RealCoffeeiOS/Info.plist",
            "RealCoffeeiOSAutoFill/Info.plist",
        ]
        for relativePath in plistPaths {
            let data = try Data(contentsOf: appleDirectory.appendingPathComponent(relativePath))
            let plist = try #require(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            )
            #expect(plist["RCAllowStorageFallback"] as? String == "$(RC_ALLOW_STORAGE_FALLBACK)")
        }

        let project = try String(
            contentsOf: appleDirectory.appendingPathComponent("project.yml"),
            encoding: .utf8
        )
        #expect(project.contains("RC_ALLOW_STORAGE_FALLBACK: $(RC_ALLOW_STORAGE_FALLBACK_$(CODE_SIGNING_ALLOWED))"))
        #expect(project.contains("RC_ALLOW_STORAGE_FALLBACK_NO: \"YES\""))
        #expect(!project.contains("RC_ALLOW_STORAGE_FALLBACK_YES"))
        #expect(project.components(separatedBy: "RC_ALLOW_STORAGE_FALLBACK:").count == 2)

        let repoRoot = appleDirectory.deletingLastPathComponent()
        let packageScript = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/package-macos.sh"),
            encoding: .utf8
        )
        #expect(!packageScript.contains("RC_ALLOW_STORAGE_FALLBACK"))
        #expect(!packageScript.contains("CODE_SIGNING_ALLOWED"))
    }
    #endif
}
