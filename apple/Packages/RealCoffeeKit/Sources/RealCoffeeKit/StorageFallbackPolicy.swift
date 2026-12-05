import Foundation

public enum StorageFallbackPolicy: Sendable, Equatable {
    case forbidden
    case allowed

    public static let infoDictionaryKey = "RCAllowStorageFallback"
    public static let infoDictionaryEnabledValue = "YES"

    public static func resolve(infoDictionary: [String: Any]?) -> StorageFallbackPolicy {
        guard let value = infoDictionary?[infoDictionaryKey] as? String,
              value == infoDictionaryEnabledValue
        else {
            return .forbidden
        }
        return .allowed
    }

    public static var bundleDefault: StorageFallbackPolicy {
        resolve(infoDictionary: Bundle.main.infoDictionary)
    }
}

public enum EnvironmentConfigurationError: Error, Sendable, Equatable, LocalizedError {
    case appGroupContainerUnavailable(identifier: String)
    case keychainAccessGroupUnavailable
    case sharedDefaultsUnavailable(identifier: String)
    case storageMigrationFailed

    public var errorDescription: String? {
        switch self {
        case .appGroupContainerUnavailable(let identifier):
            return "Real Coffee cannot open its shared storage (App Group \(identifier)). Install a correctly signed build."
        case .keychainAccessGroupUnavailable:
            return "Real Coffee cannot reach its shared Keychain group. Install a correctly signed build."
        case .sharedDefaultsUnavailable(let identifier):
            return "Real Coffee cannot open its shared settings (App Group \(identifier)). Install a correctly signed build."
        case .storageMigrationFailed:
            return "Real Coffee could not move its existing vault data into shared storage. Your existing data was left untouched."
        }
    }
}
