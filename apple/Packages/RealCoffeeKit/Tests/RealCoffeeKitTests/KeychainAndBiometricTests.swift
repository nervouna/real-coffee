import Foundation
import Security
import Testing
@testable import RealCoffeeKit

final class MockKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: KeychainWriteRequest] = [:]
    private(set) var writeHistory: [KeychainWriteRequest] = []
    private(set) var deleteHistory: [KeychainLookupQuery] = []

    func save(_ request: KeychainWriteRequest) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = KeychainLookupQuery(
            service: request.service,
            account: request.account,
            accessGroup: request.accessGroup
        )
        storage[key] = request
        writeHistory.append(request)
    }

    func load(_ query: KeychainLookupQuery) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[query]?.data
    }

    func delete(_ query: KeychainLookupQuery) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: query)
        deleteHistory.append(query)
    }

    func lastWrite(forAccount account: String) -> KeychainWriteRequest? {
        lock.lock()
        defer { lock.unlock() }
        return writeHistory.last { $0.account == account }
    }

    var itemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }
}

final class MockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    private(set) var callCount = 0
    private(set) var lastReason: String?
    private(set) var lastAllowDevicePasscodeFallback: Bool?

    init(
        available: Bool = true,
        nextResult: Result<Void, BiometricAuthError> = .success(())
    ) {
        self.available = available
        self.nextResult = nextResult
    }

    func isBiometricAvailable(allowDevicePasscodeFallback: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let result = lock.withLock {
            callCount += 1
            lastReason = reason
            lastAllowDevicePasscodeFallback = allowDevicePasscodeFallback
            return nextResult
        }
        try result.get()
    }
}

@Suite
struct KeychainAndBiometricTests {
    private let expectedAccessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

    @Test
    func userKeySaveLoadDeleteUsesWhenUnlockedThisDeviceOnlyAndAccessGroup() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(
            service: "com.nervouna.realcoffee.test",
            accessGroup: "T7976FL2LP.com.nervouna.realcoffee.shared",
            backend: backend
        )
        let keyBytes = Data(repeating: 0x4b, count: 64)

        try store.saveUserKey(keyBytes)

        let write = try #require(backend.lastWrite(forAccount: KeychainStore.userKeyAccount))
        #expect(write.accessible == expectedAccessible)
        #expect(write.accessGroup == "T7976FL2LP.com.nervouna.realcoffee.shared")
        #expect(write.service == "com.nervouna.realcoffee.test")
        #expect(try store.loadUserKey() == keyBytes)
        #expect(try store.hasUserKey())

        try store.deleteUserKey()
        #expect(try store.loadUserKey() == nil)
        #expect(!(try store.hasUserKey()))
    }

    @Test
    func emptyUserKeyIsRejected() {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "com.nervouna.realcoffee.test", backend: backend)

        #expect(throws: KeychainStoreError.invalidData) {
            try store.saveUserKey(Data())
        }
        #expect(backend.itemCount == 0)
    }

    @Test
    func sessionTokensAndMetadataRoundTripAndClearAll() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(
            service: "com.nervouna.realcoffee.test",
            accessGroup: "T7976FL2LP.com.nervouna.realcoffee.shared",
            backend: backend
        )

        let tokens = FfiSessionTokens(
            accessToken: "secret-access-token-123",
            tokenType: "Bearer",
            refreshToken: "secret-refresh-token-456",
            twoFactorToken: "secret-2fa-token-789"
        )
        let metadata = KeychainAccountMetadata(
            baseUrl: "https://vault.example.com",
            email: "alice@example.com",
            deviceId: "mac-device-1"
        )

        try store.saveSessionTokens(tokens)
        try store.saveAccountMetadata(metadata)

        let tokensWrite = try #require(backend.lastWrite(forAccount: KeychainStore.sessionTokensAccount))
        let metadataWrite = try #require(backend.lastWrite(forAccount: KeychainStore.accountMetadataAccount))
        #expect(tokensWrite.accessible == expectedAccessible)
        #expect(metadataWrite.accessible == expectedAccessible)
        #expect(tokensWrite.accessGroup == "T7976FL2LP.com.nervouna.realcoffee.shared")
        #expect(metadataWrite.accessGroup == "T7976FL2LP.com.nervouna.realcoffee.shared")

        #expect(!String(reflecting: tokensWrite).contains("secret-access-token-123"))
        #expect(!String(reflecting: tokensWrite).contains("secret-refresh-token-456"))

        #expect(try store.loadSessionTokens() == tokens)
        #expect(try store.loadAccountMetadata() == metadata)

        try store.clearAll()
        #expect(try store.loadUserKey() == nil)
        #expect(try store.loadSessionTokens() == nil)
        #expect(try store.loadAccountMetadata() == nil)
        #expect(backend.itemCount == 0)
    }

    @Test
    func mockBiometricAuthenticatorSupportsPasscodeFallbackAndFailureStates() async throws {
        let mock = MockBiometricAuthenticator(available: true, nextResult: .success(()))
        #expect(mock.isBiometricAvailable(allowDevicePasscodeFallback: false))

        try await mock.authenticate(reason: "Unlock vault", allowDevicePasscodeFallback: true)
        #expect(mock.callCount == 1)
        #expect(mock.lastReason == "Unlock vault")
        #expect(mock.lastAllowDevicePasscodeFallback == true)

        mock.nextResult = .failure(.cancelled)
        await #expect(throws: BiometricAuthError.cancelled) {
            try await mock.authenticate(reason: "Unlock vault", allowDevicePasscodeFallback: false)
        }
    }

    @Test
    func securityBackendBuildsWhenUnlockedThisDeviceOnlyAttributes() throws {
        let backend = SecurityKeychainBackend()
        let request = KeychainWriteRequest(
            service: "com.nervouna.realcoffee.vault",
            account: KeychainStore.userKeyAccount,
            accessGroup: "T7976FL2LP.com.nervouna.realcoffee.shared",
            accessible: expectedAccessible,
            data: Data([0x01, 0x02, 0x03])
        )

        let addAttrs = backend.makeAddAttributes(for: request, includeDataProtection: true)
        #expect(addAttrs[kSecClass as String] as? String == (kSecClassGenericPassword as String))
        #expect(addAttrs[kSecAttrService as String] as? String == "com.nervouna.realcoffee.vault")
        #expect(addAttrs[kSecAttrAccount as String] as? String == KeychainStore.userKeyAccount)
        #expect(addAttrs[kSecAttrAccessGroup as String] as? String == "T7976FL2LP.com.nervouna.realcoffee.shared")
        #expect(addAttrs[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(addAttrs[kSecValueData as String] as? Data == Data([0x01, 0x02, 0x03]))
        let accessibleRef = addAttrs[kSecAttrAccessible as String] as! CFString
        #expect((accessibleRef as String) == expectedAccessible)

        let lookup = KeychainLookupQuery(
            service: "com.nervouna.realcoffee.vault",
            account: KeychainStore.sessionTokensAccount,
            accessGroup: nil
        )
        let loadQuery = backend.makeLoadQuery(for: lookup, includeDataProtection: false)
        #expect(loadQuery[kSecAttrAccessGroup as String] == nil)
        #expect(loadQuery[kSecUseDataProtectionKeychain as String] == nil)
        #expect(loadQuery[kSecReturnData as String] as? Bool == true)

        let liveAuthenticator = LocalAuthenticationBiometricAuthenticator(
            localizedFallbackTitle: "Use Master Password"
        )
        #expect(liveAuthenticator.localizedFallbackTitle == "Use Master Password")
        _ = liveAuthenticator.isBiometricAvailable(allowDevicePasscodeFallback: false)
    }
}
