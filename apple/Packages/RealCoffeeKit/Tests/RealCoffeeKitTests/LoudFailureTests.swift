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
        let payload = Data("vault-bytes".utf8)
        try payload.write(to: legacy.appendingPathComponent("vault.db"))

        let environment = try AppEnvironment.live(
            appGroupIdentifier: suite,
            entitledAppGroups: [suite],
            entitledKeychainGroups: [keychainGroup],
            groupContainerURLProvider: { _ in container },
            applicationSupportDirectoryProvider: { support },
            infoDictionary: [:]
        )

        #expect(try Data(contentsOf: environment.storagePaths.databaseURL) == payload)
        #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vault.db").path))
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
        let live = VaultStore.liveOrUnavailable(
            storageFallback: .forbidden,
            crossProcessNotifier: InProcessCrossProcessNotifier()
        )
        let failure = try #require(live.configurationFailure)
        #expect(failure.contains("signed build"))
        #expect(live.store.status == .signedOut)
        #expect(live.store.environment.storagePaths.source == .custom)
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
