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

    public static func currentKeychainAccessGroups() -> [String] {
        copyStringArrayEntitlement("keychain-access-groups") ?? []
    }

    public static func resolveKeychainAccessGroup(
        matchingSuffix suffix: String,
        entitledGroups: [String]? = nil
    ) -> String? {
        let groups = entitledGroups ?? currentKeychainAccessGroups()
        return groups.first { group in
            group == suffix || group.hasSuffix(".\(suffix)")
        }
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

    public static func resolve(
        appGroupIdentifier: String = AppEnvironment.defaultAppGroupIdentifier,
        applicationSupportSubdirectory: String = AppEnvironment.defaultApplicationSupportSubdirectory,
        databaseFilename: String = AppEnvironment.defaultDatabaseFilename,
        customBaseDirectory: URL? = nil,
        entitledAppGroups: Set<String>? = nil,
        groupContainerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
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
           let containerURL = groupContainerURLProvider(appGroupIdentifier) {
            return StoragePaths(
                baseDirectory: containerURL,
                databaseFilename: databaseFilename,
                source: .appGroup(identifier: appGroupIdentifier)
            )
        }

        let appSupportURL = try applicationSupportDirectoryProvider()
        let fallbackDirectory = appSupportURL.appendingPathComponent(
            applicationSupportSubdirectory,
            isDirectory: true
        )
        return StoragePaths(
            baseDirectory: fallbackDirectory,
            databaseFilename: databaseFilename,
            source: .applicationSupport
        )
    }
}

public struct AppEnvironment: Sendable, Equatable {
    public static let defaultAppGroupIdentifier = "group.com.nervouna.realcoffee"
    public static let defaultKeychainService = "com.nervouna.realcoffee.vault"
    public static let defaultKeychainAccessGroupSuffix = "com.nervouna.realcoffee.shared"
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
        appGroupIdentifier: String = defaultAppGroupIdentifier,
        keychainService: String = defaultKeychainService,
        keychainAccessGroupSuffix: String = defaultKeychainAccessGroupSuffix,
        deviceName: String = defaultDeviceName
    ) throws -> AppEnvironment {
        let paths = try StoragePaths.resolve(appGroupIdentifier: appGroupIdentifier)
        let accessGroup = EntitlementInspector.resolveKeychainAccessGroup(
            matchingSuffix: keychainAccessGroupSuffix
        )
        return AppEnvironment(
            appGroupIdentifier: appGroupIdentifier,
            keychainService: keychainService,
            keychainAccessGroup: accessGroup,
            storagePaths: paths,
            deviceName: deviceName
        )
    }

    public func sharedUserDefaults(
        entitledAppGroups: Set<String>? = nil,
        groupContainerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        },
        userDefaultsFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }
    ) -> UserDefaults {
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
        return .standard
    }
}
