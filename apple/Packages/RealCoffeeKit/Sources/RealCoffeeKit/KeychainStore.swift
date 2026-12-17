import Foundation
import LocalAuthentication
import Security

public enum KeychainAccessControl: Sendable, Equatable {
    case biometryCurrentSet
    case biometryCurrentSetOrDevicePasscode

    var flags: SecAccessControlCreateFlags {
        switch self {
        case .biometryCurrentSet:
            return [.biometryCurrentSet]
        case .biometryCurrentSetOrDevicePasscode:
            return [.biometryCurrentSet, .or, .devicePasscode]
        }
    }
}

public enum KeychainItemProtection: Sendable, Equatable {
    case unprotected
    case authenticationRequired
}

public struct KeychainWriteRequest: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let service: String
    public let account: String
    public let accessGroup: String?
    public let accessible: String
    public let accessControl: KeychainAccessControl?
    public let data: Data

    public init(
        service: String,
        account: String,
        accessGroup: String?,
        accessible: String,
        accessControl: KeychainAccessControl? = nil,
        data: Data
    ) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.accessible = accessible
        self.accessControl = accessControl
        self.data = data
    }

    public var description: String {
        "KeychainWriteRequest(service: \(service), account: \(account), accessGroup: \(accessGroup ?? "nil"), accessible: \(accessible), accessControl: \(accessControl.map { String(describing: $0) } ?? "nil"), dataBytes: \(data.count))"
    }

    public var debugDescription: String {
        description
    }
}

public struct KeychainLookupQuery: Sendable, Equatable, Hashable {
    public let service: String
    public let account: String
    public let accessGroup: String?

    public init(service: String, account: String, accessGroup: String?) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
    }
}

public protocol KeychainBackend: Sendable {
    func save(_ request: KeychainWriteRequest) throws
    func load(_ query: KeychainLookupQuery) throws -> Data?
    func delete(_ query: KeychainLookupQuery) throws
    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data?
    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data?
    func exists(_ query: KeychainLookupQuery) throws -> Bool
    func protection(of query: KeychainLookupQuery) throws -> KeychainItemProtection?
}

public extension KeychainBackend {
    func exists(_ query: KeychainLookupQuery) throws -> Bool {
        try load(query) != nil
    }

    func protection(of query: KeychainLookupQuery) throws -> KeychainItemProtection? {
        try load(query) == nil ? nil : .authenticationRequired
    }
}

public enum KeychainStoreError: Error, Sendable, Equatable {
    case osStatus(OSStatus)
    case interactionNotAllowed
    case unexpectedResult
    case invalidData
    case encodingFailed
    case decodingFailed
}

public struct KeychainAccountMetadata: Codable, Sendable, Equatable {
    public let baseUrl: String
    public let email: String
    public let deviceId: String

    public init(baseUrl: String, email: String, deviceId: String) {
        self.baseUrl = baseUrl
        self.email = email
        self.deviceId = deviceId
    }
}

private struct StoredSessionTokens: Codable {
    let accessToken: String
    let tokenType: String
    let refreshToken: String?
    let twoFactorToken: String?
}

public struct SecurityKeychainBackend: KeychainBackend {
    private let useDataProtectionKeychain: Bool?

    public init(useDataProtectionKeychain: Bool? = nil) {
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    public func save(_ request: KeychainWriteRequest) throws {
        let shouldUseDataProtection = useDataProtectionKeychain ?? true
        let status = try addItem(request, includeDataProtection: shouldUseDataProtection)
        if status == errSecMissingEntitlement,
           useDataProtectionKeychain == nil,
           request.accessGroup == nil,
           request.accessControl == nil {
            let legacyStatus = try addItem(request, includeDataProtection: false)
            guard legacyStatus == errSecSuccess else {
                throw KeychainStoreError.osStatus(legacyStatus)
            }
            return
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.osStatus(status)
        }
    }

    public func load(_ query: KeychainLookupQuery) throws -> Data? {
        let shouldUseDataProtection = useDataProtectionKeychain ?? true
        let (status, result) = copyMatching(query, includeDataProtection: shouldUseDataProtection)
        if status == errSecMissingEntitlement,
           useDataProtectionKeychain == nil,
           query.accessGroup == nil {
            return try interpretCopyMatching(copyMatching(query, includeDataProtection: false))
        }
        return try interpretCopyMatching((status, result))
    }

    public func delete(_ query: KeychainLookupQuery) throws {
        let shouldUseDataProtection = useDataProtectionKeychain ?? true
        let status = deleteMatching(query, includeDataProtection: shouldUseDataProtection)
        if status == errSecMissingEntitlement,
           useDataProtectionKeychain == nil,
           query.accessGroup == nil {
            let legacyStatus = deleteMatching(query, includeDataProtection: false)
            guard legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound else {
                throw KeychainStoreError.osStatus(legacyStatus)
            }
            return
        }
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status)
        }
    }

    public func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        let attributes = makeAuthenticatedLoadQuery(
            for: query,
            reason: reason,
            includeDataProtection: useDataProtectionKeychain ?? true
        )
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        return try interpretCopyMatching((status, result))
    }

    public func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        let context = LAContext()
        try LocalAuthenticationBiometricAuthenticator.evaluateBiometricsOnly(context, reason: reason)
        let attributes = makeBiometryOnlyLoadQuery(
            for: query,
            context: context,
            includeDataProtection: useDataProtectionKeychain ?? true
        )
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        return try interpretCopyMatching((status, result))
    }

    public func exists(_ query: KeychainLookupQuery) throws -> Bool {
        let attributes = makeExistenceQuery(
            for: query,
            includeDataProtection: useDataProtectionKeychain ?? true
        )
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        switch status {
        case errSecSuccess, errSecInteractionNotAllowed:
            return true
        case errSecItemNotFound:
            return false
        default:
            throw KeychainStoreError.osStatus(status)
        }
    }

    public func protection(of query: KeychainLookupQuery) throws -> KeychainItemProtection? {
        let attributes = makeProtectionProbeQuery(
            for: query,
            includeDataProtection: useDataProtectionKeychain ?? true
        )
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return .unprotected
        case errSecItemNotFound:
            return nil
        default:
            return .authenticationRequired
        }
    }

    func makeAddAttributes(
        for request: KeychainWriteRequest,
        includeDataProtection: Bool
    ) throws -> [String: Any] {
        var attributes = makeBaseAttributes(
            service: request.service,
            account: request.account,
            accessGroup: request.accessGroup,
            includeDataProtection: includeDataProtection
        )
        if let accessControl = request.accessControl {
            var error: Unmanaged<CFError>?
            guard let object = SecAccessControlCreateWithFlags(
                nil,
                request.accessible as CFString,
                accessControl.flags,
                &error
            ) else {
                error?.release()
                throw KeychainStoreError.osStatus(errSecParam)
            }
            attributes[kSecAttrAccessControl as String] = object
        } else if includeDataProtection {
            attributes[kSecAttrAccessible as String] = request.accessible as CFString
        }
        attributes[kSecValueData as String] = request.data
        return attributes
    }

    func makeLoadQuery(
        for query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> [String: Any] {
        var attributes = makeBaseAttributes(
            service: query.service,
            account: query.account,
            accessGroup: query.accessGroup,
            includeDataProtection: includeDataProtection
        )
        attributes[kSecReturnData as String] = kCFBooleanTrue
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        return attributes
    }

    func makeAuthenticatedLoadQuery(
        for query: KeychainLookupQuery,
        reason: String,
        includeDataProtection: Bool
    ) -> [String: Any] {
        let context = LAContext()
        context.localizedReason = reason
        var attributes = makeBaseAttributes(
            service: query.service,
            account: query.account,
            accessGroup: query.accessGroup,
            includeDataProtection: includeDataProtection
        )
        attributes[kSecReturnData as String] = kCFBooleanTrue
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecUseAuthenticationContext as String] = context
        return attributes
    }

    func makeBiometryOnlyLoadQuery(
        for query: KeychainLookupQuery,
        context: LAContext,
        includeDataProtection: Bool
    ) -> [String: Any] {
        context.interactionNotAllowed = true
        var attributes = makeLoadQuery(for: query, includeDataProtection: includeDataProtection)
        attributes[kSecUseAuthenticationContext as String] = context
        return attributes
    }

    func makeExistenceQuery(
        for query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        var attributes = makeBaseAttributes(
            service: query.service,
            account: query.account,
            accessGroup: query.accessGroup,
            includeDataProtection: includeDataProtection
        )
        attributes[kSecReturnAttributes as String] = kCFBooleanTrue
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecUseAuthenticationContext as String] = context
        return attributes
    }

    func makeProtectionProbeQuery(
        for query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> [String: Any] {
        var attributes = makeExistenceQuery(for: query, includeDataProtection: includeDataProtection)
        attributes[kSecReturnAttributes as String] = nil
        attributes[kSecReturnData as String] = kCFBooleanTrue
        return attributes
    }

    func makeDeleteQuery(
        for query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> [String: Any] {
        makeBaseAttributes(
            service: query.service,
            account: query.account,
            accessGroup: query.accessGroup,
            includeDataProtection: includeDataProtection
        )
    }

    private func addItem(_ request: KeychainWriteRequest, includeDataProtection: Bool) throws -> OSStatus {
        let attributes = try makeAddAttributes(for: request, includeDataProtection: includeDataProtection)
        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let lookup = KeychainLookupQuery(
                service: request.service,
                account: request.account,
                accessGroup: request.accessGroup
            )
            let deleteStatus = deleteMatching(lookup, includeDataProtection: includeDataProtection)
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
                return deleteStatus
            }
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        return status
    }

    private func copyMatching(
        _ query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> (OSStatus, CFTypeRef?) {
        let attributes = makeLoadQuery(for: query, includeDataProtection: includeDataProtection)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        return (status, result)
    }

    private func interpretCopyMatching(_ outcome: (OSStatus, CFTypeRef?)) throws -> Data? {
        let (status, result) = outcome
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.osStatus(status)
        }
        guard let data = result as? Data else {
            throw KeychainStoreError.unexpectedResult
        }
        return data
    }

    private func deleteMatching(
        _ query: KeychainLookupQuery,
        includeDataProtection: Bool
    ) -> OSStatus {
        let attributes = makeDeleteQuery(for: query, includeDataProtection: includeDataProtection)
        return SecItemDelete(attributes as CFDictionary)
    }

    private func makeBaseAttributes(
        service: String,
        account: String,
        accessGroup: String?,
        includeDataProtection: Bool
    ) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            attributes[kSecAttrAccessGroup as String] = accessGroup
        }
        if includeDataProtection {
            attributes[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue
        }
        return attributes
    }
}

public final class KeychainStore: Sendable {
    public static let userKeyAccount = "user_key_bytes"
    public static let sessionTokensAccount = "auth_session_tokens"
    public static let accountMetadataAccount = "account_metadata"
    public static let userKeyUnlockReason = "Unlock Real Coffee"

    private static let requiredAccessibility = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

    public let service: String
    public let accessGroup: String?
    private let backend: any KeychainBackend
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(
        service: String = AppEnvironment.defaultKeychainService,
        accessGroup: String? = nil,
        backend: any KeychainBackend = SecurityKeychainBackend()
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.backend = backend
    }

    public convenience init(
        environment: AppEnvironment,
        backend: any KeychainBackend = SecurityKeychainBackend()
    ) {
        self.init(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: backend
        )
    }

    public func saveUserKey(_ userKey: Data, allowDevicePasscodeFallback: Bool = false) throws {
        guard !userKey.isEmpty else {
            throw KeychainStoreError.invalidData
        }
        try saveRaw(
            userKey,
            account: Self.userKeyAccount,
            accessControl: allowDevicePasscodeFallback ? .biometryCurrentSetOrDevicePasscode : .biometryCurrentSet
        )
    }

    public func loadUserKey() throws -> Data? {
        let query = lookupQuery(account: Self.userKeyAccount)
        return try Self.readUserKey {
            do {
                return try backend.loadAuthenticated(query, reason: Self.userKeyUnlockReason)
            } catch KeychainStoreError.osStatus(errSecInteractionNotAllowed) {
                throw KeychainStoreError.interactionNotAllowed
            }
        }
    }

    public func loadUserKeyWithBiometricsOnly(reason: String) throws -> Data? {
        let query = lookupQuery(account: Self.userKeyAccount)
        return try Self.readUserKey {
            try backend.loadWithBiometricsOnly(query, reason: reason)
        }
    }

    private static func readUserKey(_ read: () throws -> Data?) throws -> Data? {
        let data: Data?
        do {
            data = try read()
        } catch KeychainStoreError.osStatus(let status) {
            switch status {
            case errSecUserCanceled:
                throw BiometricAuthError.cancelled
            case errSecAuthFailed:
                throw BiometricAuthError.failed("Biometric authentication failed.")
            case errSecNotAvailable:
                throw BiometricAuthError.unavailable("Biometric authentication is unavailable.")
            default:
                throw KeychainStoreError.osStatus(status)
            }
        }
        guard let data, !data.isEmpty else {
            return nil
        }
        return data
    }

    public func hasUserKey() throws -> Bool {
        try backend.exists(lookupQuery(account: Self.userKeyAccount))
    }

    @discardableResult
    public func removeLegacyUserKeyIfUnprotected() throws -> Bool {
        let query = lookupQuery(account: Self.userKeyAccount)
        guard try backend.protection(of: query) == .unprotected else {
            return false
        }
        try backend.delete(query)
        return true
    }

    public func deleteUserKey() throws {
        try deleteRaw(account: Self.userKeyAccount)
    }

    public func saveSessionTokens(_ tokens: FfiSessionTokens) throws {
        guard !tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw KeychainStoreError.invalidData
        }
        let payload = StoredSessionTokens(
            accessToken: tokens.accessToken,
            tokenType: tokens.tokenType,
            refreshToken: tokens.refreshToken,
            twoFactorToken: tokens.twoFactorToken
        )
        let data: Data
        do {
            data = try encoder.encode(payload)
        } catch {
            throw KeychainStoreError.encodingFailed
        }
        try saveRaw(data, account: Self.sessionTokensAccount)
    }

    public func loadSessionTokens() throws -> FfiSessionTokens? {
        guard let data = try loadRaw(account: Self.sessionTokensAccount) else {
            return nil
        }
        let payload: StoredSessionTokens
        do {
            payload = try decoder.decode(StoredSessionTokens.self, from: data)
        } catch {
            throw KeychainStoreError.decodingFailed
        }
        return FfiSessionTokens(
            accessToken: payload.accessToken,
            tokenType: payload.tokenType,
            refreshToken: payload.refreshToken,
            twoFactorToken: payload.twoFactorToken
        )
    }

    public func deleteSessionTokens() throws {
        try deleteRaw(account: Self.sessionTokensAccount)
    }

    public func saveAccountMetadata(_ metadata: KeychainAccountMetadata) throws {
        guard !metadata.baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !metadata.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !metadata.deviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw KeychainStoreError.invalidData
        }
        let data: Data
        do {
            data = try encoder.encode(metadata)
        } catch {
            throw KeychainStoreError.encodingFailed
        }
        try saveRaw(data, account: Self.accountMetadataAccount)
    }

    public func loadAccountMetadata() throws -> KeychainAccountMetadata? {
        guard let data = try loadRaw(account: Self.accountMetadataAccount) else {
            return nil
        }
        do {
            return try decoder.decode(KeychainAccountMetadata.self, from: data)
        } catch {
            throw KeychainStoreError.decodingFailed
        }
    }

    public func deleteAccountMetadata() throws {
        try deleteRaw(account: Self.accountMetadataAccount)
    }

    public func clearAll() throws {
        try deleteUserKey()
        try deleteSessionTokens()
        try deleteAccountMetadata()
    }

    private func lookupQuery(account: String) -> KeychainLookupQuery {
        KeychainLookupQuery(service: service, account: account, accessGroup: accessGroup)
    }

    private func saveRaw(
        _ data: Data,
        account: String,
        accessControl: KeychainAccessControl? = nil
    ) throws {
        let request = KeychainWriteRequest(
            service: service,
            account: account,
            accessGroup: accessGroup,
            accessible: Self.requiredAccessibility,
            accessControl: accessControl,
            data: data
        )
        try backend.save(request)
    }

    private func loadRaw(account: String) throws -> Data? {
        let query = KeychainLookupQuery(
            service: service,
            account: account,
            accessGroup: accessGroup
        )
        return try backend.load(query)
    }

    private func deleteRaw(account: String) throws {
        let query = KeychainLookupQuery(
            service: service,
            account: account,
            accessGroup: accessGroup
        )
        try backend.delete(query)
    }
}
