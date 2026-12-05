import Foundation
import Security

public enum StorageLocationSource: Sendable, Equatable {
    case appGroup(identifier: String)
    case applicationSupport
    case custom
}

public enum EntitlementInspector {
    public static func currentApplicationGroups() -> Set<String> {
        guard let array = copyStringArrayEntitlement("com.apple.security.application-groups") else {
            return []
        }
        return Set(array)
    }

    public static func resolveApplicationGroup(
        matchingSuffix suffix: String,
        entitledGroups: Set<String>? = nil
    ) -> String? {
        let groups = entitledGroups ?? currentApplicationGroups()
        let dotSuffix = ".\(suffix)"
        if let teamPrefixed = groups
            .sorted()
            .first(where: { $0.hasSuffix(dotSuffix) && !$0.hasPrefix("group.") }) {
            return teamPrefixed
        }
        if groups.contains(suffix) {
            return suffix
        }
        let groupPrefixed = "group.\(suffix)"
        if groups.contains(groupPrefixed) {
            return groupPrefixed
        }
        return nil
    }

    public static func currentKeychainAccessGroups() -> [String] {
        copyStringArrayEntitlement("keychain-access-groups") ?? []
    }

    public static func resolveKeychainAccessGroup(
        matchingSuffix suffix: String,
        entitledGroups: [String]? = nil,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String? {
        #if os(iOS)
        if let entitledGroups {
            return entitledGroups.first { group in
                group == suffix || group.hasSuffix(".\(suffix)")
            }
        }
        guard let rawPrefix = infoDictionary?["RCAppIdentifierPrefix"] as? String else {
            return nil
        }
        let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, prefix != ".", !prefix.contains("$(") else {
            return nil
        }
        let normalizedPrefix = prefix.hasSuffix(".") ? prefix : "\(prefix)."
        return "\(normalizedPrefix)\(suffix)"
        #else
        let groups = entitledGroups ?? currentKeychainAccessGroups()
        return groups.first { group in
            group == suffix || group.hasSuffix(".\(suffix)")
        }
        #endif
    }

    private static func copyStringArrayEntitlement(_ key: String) -> [String]? {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else {
            return nil
        }
        guard let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else {
            return nil
        }
        return value as? [String]
        #else
        return nil
        #endif
    }
}

public struct StoragePaths: Sendable, Equatable {
    public let baseDirectory: URL
    public let databaseURL: URL
    public let source: StorageLocationSource

    public init(
        baseDirectory: URL,
        databaseFilename: String = AppEnvironment.defaultDatabaseFilename,
        source: StorageLocationSource
    ) {
        self.baseDirectory = baseDirectory
        self.databaseURL = baseDirectory.appendingPathComponent(databaseFilename, isDirectory: false)
        self.source = source
    }

    public func ensureDirectoryExists(fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }

    public static func isContainerWritable(_ containerURL: URL) -> Bool {
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: containerURL, withIntermediateDirectories: true)
            let probeURL = containerURL.appendingPathComponent(".rc-probe-\(UUID().uuidString)", isDirectory: false)
            try Data().write(to: probeURL, options: .withoutOverwriting)
            try fileManager.removeItem(at: probeURL)
            return true
        } catch {
            return false
        }
    }

    public static func resolve(
        appGroupIdentifier: String = AppEnvironment.defaultAppGroupIdentifier,
        applicationSupportSubdirectory: String = AppEnvironment.defaultApplicationSupportSubdirectory,
        databaseFilename: String = AppEnvironment.defaultDatabaseFilename,
        customBaseDirectory: URL? = nil,
        entitledAppGroups: Set<String>? = nil,
        groupContainerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        containerAccessibilityCheck: (URL) -> Bool = {
            StoragePaths.isContainerWritable($0)
        },
        storageFallback: StorageFallbackPolicy = .forbidden,
        applicationSupportDirectoryProvider: () throws -> URL = {
            try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        }
    ) throws -> StoragePaths {
        if let customBaseDirectory {
            return StoragePaths(
                baseDirectory: customBaseDirectory,
                databaseFilename: databaseFilename,
                source: .custom
            )
        }

        let shouldTryAppGroup: Bool
        if let entitledAppGroups {
            shouldTryAppGroup = entitledAppGroups.contains(appGroupIdentifier)
        } else {
            #if os(macOS)
            shouldTryAppGroup = EntitlementInspector.currentApplicationGroups().contains(appGroupIdentifier)
            #else
            shouldTryAppGroup = true
            #endif
        }

        if shouldTryAppGroup,
           let containerURL = groupContainerURLProvider(appGroupIdentifier),
           containerAccessibilityCheck(containerURL) {
            return StoragePaths(
                baseDirectory: containerURL,
                databaseFilename: databaseFilename,
                source: .appGroup(identifier: appGroupIdentifier)
            )
        }

        guard storageFallback == .allowed else {
            throw EnvironmentConfigurationError.appGroupContainerUnavailable(identifier: appGroupIdentifier)
        }

        let fallbackDirectory = try applicationSupportDirectory(
            subdirectory: applicationSupportSubdirectory,
            provider: applicationSupportDirectoryProvider
        )
        return StoragePaths(
            baseDirectory: fallbackDirectory,
            databaseFilename: databaseFilename,
            source: .applicationSupport
        )
    }

    public static func applicationSupportDirectory(
        subdirectory: String = AppEnvironment.defaultApplicationSupportSubdirectory,
        provider: () throws -> URL = {
            try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        }
    ) throws -> URL {
        try provider().appendingPathComponent(subdirectory, isDirectory: true)
    }
}

public struct AppEnvironment: Sendable, Equatable {
    public static let defaultAppGroupSuffix = "io.damao.realcoffee"
    public static let defaultAppGroupIdentifier = "group.io.damao.realcoffee"
    public static let defaultKeychainService = "io.damao.realcoffee.vault"
    public static let defaultKeychainAccessGroupSuffix = "io.damao.realcoffee.shared"
    public static let defaultApplicationSupportSubdirectory = "RealCoffee"
    public static let defaultDatabaseFilename = "vault.db"
    #if os(iOS)
    public static let defaultDeviceName = "Real Coffee iOS"
    #else
    public static let defaultDeviceName = "Real Coffee macOS"
    #endif

    public let appGroupIdentifier: String
    public let keychainService: String
    public let keychainAccessGroup: String?
    public let storagePaths: StoragePaths
    public let deviceName: String
    public var legacyStorageDirectories: [URL] = []

    public init(
        appGroupIdentifier: String = AppEnvironment.defaultAppGroupIdentifier,
        keychainService: String = AppEnvironment.defaultKeychainService,
        keychainAccessGroup: String? = nil,
        storagePaths: StoragePaths,
        deviceName: String = AppEnvironment.defaultDeviceName
    ) {
        self.appGroupIdentifier = appGroupIdentifier
        self.keychainService = keychainService
        self.keychainAccessGroup = keychainAccessGroup
        self.storagePaths = storagePaths
        self.deviceName = deviceName
    }

    public static func live(
        appGroupIdentifier: String? = nil,
        keychainService: String = defaultKeychainService,
        keychainAccessGroupSuffix: String = defaultKeychainAccessGroupSuffix,
        deviceName: String = defaultDeviceName,
        storageFallback: StorageFallbackPolicy = .forbidden,
        entitledAppGroups: Set<String>? = nil,
        entitledKeychainGroups: [String]? = nil,
        groupContainerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        containerAccessibilityCheck: (URL) -> Bool = {
            StoragePaths.isContainerWritable($0)
        },
        applicationSupportDirectoryProvider: () throws -> URL = {
            try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: false
            )
        },
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        legacyDefaults: [UserDefaults]? = nil
    ) throws -> AppEnvironment {
        let resolvedAppGroupIdentifier: String
        if let appGroupIdentifier {
            resolvedAppGroupIdentifier = appGroupIdentifier
        } else {
            #if os(macOS)
            resolvedAppGroupIdentifier = EntitlementInspector.resolveApplicationGroup(
                matchingSuffix: defaultAppGroupSuffix,
                entitledGroups: entitledAppGroups
            ) ?? defaultAppGroupIdentifier
            #else
            resolvedAppGroupIdentifier = defaultAppGroupIdentifier
            #endif
        }
        let paths = try StoragePaths.resolve(
            appGroupIdentifier: resolvedAppGroupIdentifier,
            entitledAppGroups: entitledAppGroups,
            groupContainerURLProvider: groupContainerURLProvider,
            containerAccessibilityCheck: containerAccessibilityCheck,
            storageFallback: storageFallback,
            applicationSupportDirectoryProvider: applicationSupportDirectoryProvider
        )
        let accessGroup = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: keychainAccessGroupSuffix,
            entitledGroups: entitledKeychainGroups,
            infoDictionary: infoDictionary
        )
        if accessGroup == nil && storageFallback == .forbidden {
            throw EnvironmentConfigurationError.keychainAccessGroupUnavailable
        }
        let environment = AppEnvironment(
            appGroupIdentifier: resolvedAppGroupIdentifier,
            keychainService: keychainService,
            keychainAccessGroup: accessGroup,
            storagePaths: paths,
            deviceName: deviceName
        )
        let sharedDefaults = try environment.sharedUserDefaults(
            entitledAppGroups: entitledAppGroups,
            groupContainerURLProvider: groupContainerURLProvider,
            storageFallback: storageFallback
        )
        if case .appGroup = paths.source {
            var legacyDirectories: [URL] = []
            var hasLegacyGroup = false
            let entitled = entitledAppGroups ?? EntitlementInspector.currentApplicationGroups()
            if resolvedAppGroupIdentifier != defaultAppGroupIdentifier,
               entitled.contains(defaultAppGroupIdentifier),
               let legacyContainer = groupContainerURLProvider(defaultAppGroupIdentifier),
               containerAccessibilityCheck(legacyContainer) {
                legacyDirectories.append(legacyContainer)
                hasLegacyGroup = true
            }
            legacyDirectories.append(
                try StoragePaths.applicationSupportDirectory(provider: applicationSupportDirectoryProvider)
            )
            try StorageMigration(databaseFilename: AppEnvironment.defaultDatabaseFilename)
                .migrate(fromAny: legacyDirectories, to: paths.baseDirectory)
            let preferenceSources: [UserDefaults]
            if let legacyDefaults {
                preferenceSources = legacyDefaults
            } else {
                let legacySuite = hasLegacyGroup ? UserDefaults(suiteName: defaultAppGroupIdentifier) : nil
                preferenceSources = [legacySuite, UserDefaults.standard].compactMap { $0 }
            }
            LegacyPreferenceMigration.migrate(from: preferenceSources, to: sharedDefaults)
            var migrated = environment
            migrated.legacyStorageDirectories = legacyDirectories
            return migrated
        }
        return environment
    }

    public func sharedUserDefaults(
        entitledAppGroups: Set<String>? = nil,
        groupContainerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        userDefaultsFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) },
        storageFallback: StorageFallbackPolicy = .forbidden
    ) throws -> UserDefaults {
        let shouldTryAppGroup: Bool
        if let entitledAppGroups {
            shouldTryAppGroup = entitledAppGroups.contains(appGroupIdentifier)
        } else {
            #if os(macOS)
            shouldTryAppGroup = EntitlementInspector.currentApplicationGroups().contains(appGroupIdentifier)
            #else
            shouldTryAppGroup = groupContainerURLProvider(appGroupIdentifier) != nil
            #endif
        }
        if shouldTryAppGroup,
           let suiteDefaults = userDefaultsFactory(appGroupIdentifier) {
            return suiteDefaults
        }
        guard storageFallback == .allowed else {
            throw EnvironmentConfigurationError.sharedDefaultsUnavailable(identifier: appGroupIdentifier)
        }
        return .standard
    }
}
