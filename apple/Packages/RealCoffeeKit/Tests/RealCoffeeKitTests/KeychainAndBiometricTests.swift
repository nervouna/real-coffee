import Foundation
import LocalAuthentication
import Security
import Testing
@testable import RealCoffeeKit

final class MockKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: KeychainWriteRequest] = [:]
    private var unprotectedAccounts: Set<KeychainLookupQuery> = []
    private(set) var writeHistory: [KeychainWriteRequest] = []
    private(set) var deleteHistory: [KeychainLookupQuery] = []
    private(set) var plainLoadHistory: [KeychainLookupQuery] = []
    private(set) var authenticatedLoadReasons: [String] = []
    private(set) var existsHistory: [KeychainLookupQuery] = []
    private(set) var biometryOnlyLoadReasons: [String] = []
    var authenticationGate: (@Sendable () throws -> Void)?
    var biometryOnlyGate: (@Sendable () throws -> Void)?
    var authenticatedLoadError: Error?
    var saveError: Error?
    var saveGate: (@Sendable (KeychainWriteRequest) -> Void)?
    var invalidatedOnRead = false

    func save(_ request: KeychainWriteRequest) throws {
        saveGate?(request)
        try lock.withLock {
            if let saveError {
                throw saveError
            }
            let key = KeychainLookupQuery(
                service: request.service,
                account: request.account,
                accessGroup: request.accessGroup
            )
            storage[key] = request
            unprotectedAccounts.remove(key)
            writeHistory.append(request)
        }
    }

    func load(_ query: KeychainLookupQuery) throws -> Data? {
        lock.withLock {
            plainLoadHistory.append(query)
            return storage[query]?.data
        }
    }

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        let gate = try lock.withLock { () -> (@Sendable () throws -> Void)? in
            authenticatedLoadReasons.append(reason)
            if let authenticatedLoadError {
                throw authenticatedLoadError
            }
            return authenticationGate
        }
        try gate?()
        return lock.withLock { invalidatedOnRead ? nil : storage[query]?.data }
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        let gate = lock.withLock { () -> (@Sendable () throws -> Void)? in
            biometryOnlyLoadReasons.append(reason)
            return biometryOnlyGate
        }
        try gate?()
        return lock.withLock { storage[query]?.data }
    }

    func exists(_ query: KeychainLookupQuery) throws -> Bool {
        lock.withLock {
            existsHistory.append(query)
            return storage[query] != nil
        }
    }

    func protection(of query: KeychainLookupQuery) throws -> KeychainItemProtection? {
        lock.withLock {
            guard storage[query] != nil else {
                return nil
            }
            return unprotectedAccounts.contains(query) ? .unprotected : .authenticationRequired
        }
    }

    func delete(_ query: KeychainLookupQuery) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: query)
        unprotectedAccounts.remove(query)
        deleteHistory.append(query)
    }

    func seedLegacyUnprotectedItem(_ request: KeychainWriteRequest) {
        lock.withLock {
            let key = KeychainLookupQuery(
                service: request.service,
                account: request.account,
                accessGroup: request.accessGroup
            )
            storage[key] = request
            unprotectedAccounts.insert(key)
        }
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

final class ControlledSaveGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = 0
    private var openAll = false
    private var releasable: [@Sendable (KeychainWriteRequest) -> Bool] = []

    var enteredCount: Int {
        condition.withLock { entered }
    }

    func enter(_ request: KeychainWriteRequest) {
        condition.lock()
        defer { condition.unlock() }
        entered += 1
        condition.broadcast()
        while !openAll && !releasable.contains(where: { $0(request) }) {
            condition.wait()
        }
    }

    func release(matching predicate: @escaping @Sendable (KeychainWriteRequest) -> Bool) {
        condition.withLock {
            releasable.append(predicate)
            condition.broadcast()
        }
    }

    func releaseAll() {
        condition.withLock {
            openAll = true
            condition.broadcast()
        }
    }
}

final class MockBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    var authenticateGate: (@Sendable () async -> Void)?
    private(set) var callCount = 0
    private(set) var authenticateCallCount = 0
    private(set) var lastReason: String?
    private(set) var lastAllowDevicePasscodeFallback: Bool?
    private(set) var availabilityQueries: [Bool] = []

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
        availabilityQueries.append(allowDevicePasscodeFallback)
        return available
    }

    func authenticate(reason: String, allowDevicePasscodeFallback: Bool) async throws {
        let (result, gate) = lock.withLock {
            authenticateCallCount += 1
            lastReason = reason
            lastAllowDevicePasscodeFallback = allowDevicePasscodeFallback
            return (nextResult, authenticateGate)
        }
        await gate?()
        try result.get()
    }

    func gateKeychainRead() throws {
        let result = lock.withLock {
            callCount += 1
            return nextResult
        }
        switch result {
        case .success:
            return
        case .failure(.cancelled), .failure(.userFallback):
            throw KeychainStoreError.osStatus(errSecUserCanceled)
        case .failure(.failed):
            throw KeychainStoreError.osStatus(errSecAuthFailed)
        case .failure(.unavailable):
            throw KeychainStoreError.osStatus(errSecNotAvailable)
        }
    }

    func gateBiometryOnlyRead() throws {
        let result = lock.withLock {
            callCount += 1
            return nextResult
        }
        try result.get()
    }

    func attach(to backend: MockKeychainBackend) {
        backend.authenticationGate = { [self] in try gateKeychainRead() }
        backend.biometryOnlyGate = { [self] in try gateBiometryOnlyRead() }
    }
}

@Suite
struct KeychainAndBiometricTests {
    private let expectedAccessible = kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String

    @Test
    func userKeySaveLoadDeleteUsesWhenUnlockedThisDeviceOnlyAndAccessGroup() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(
            service: "io.damao.realcoffee.test",
            accessGroup: "T7976FL2LP.io.damao.realcoffee.shared",
            backend: backend
        )
        let keyBytes = Data(repeating: 0x4b, count: 64)

        try store.saveUserKey(keyBytes)

        let write = try #require(backend.lastWrite(forAccount: KeychainStore.userKeyAccount))
        #expect(write.accessible == expectedAccessible)
        #expect(write.accessControl == .biometryCurrentSet)
        #expect(write.accessGroup == "T7976FL2LP.io.damao.realcoffee.shared")
        #expect(write.service == "io.damao.realcoffee.test")
        #expect(try store.loadUserKey() == keyBytes)
        #expect(try store.hasUserKey())

        try store.deleteUserKey()
        #expect(try store.loadUserKey() == nil)
        #expect(!(try store.hasUserKey()))
    }

    @Test
    func emptyUserKeyIsRejected() {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)

        #expect(throws: KeychainStoreError.invalidData) {
            try store.saveUserKey(Data())
        }
        #expect(backend.itemCount == 0)
    }

    @Test
    func sessionTokensAndMetadataRoundTripAndClearAll() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(
            service: "io.damao.realcoffee.test",
            accessGroup: "T7976FL2LP.io.damao.realcoffee.shared",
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
        #expect(tokensWrite.accessControl == nil)
        #expect(metadataWrite.accessControl == nil)
        #expect(tokensWrite.accessGroup == "T7976FL2LP.io.damao.realcoffee.shared")
        #expect(metadataWrite.accessGroup == "T7976FL2LP.io.damao.realcoffee.shared")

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
        #expect(mock.authenticateCallCount == 1)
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
            service: "io.damao.realcoffee.vault",
            account: KeychainStore.userKeyAccount,
            accessGroup: "T7976FL2LP.io.damao.realcoffee.shared",
            accessible: expectedAccessible,
            data: Data([0x01, 0x02, 0x03])
        )

        let addAttrs = try backend.makeAddAttributes(for: request, includeDataProtection: true)
        #expect(addAttrs[kSecClass as String] as? String == (kSecClassGenericPassword as String))
        #expect(addAttrs[kSecAttrService as String] as? String == "io.damao.realcoffee.vault")
        #expect(addAttrs[kSecAttrAccount as String] as? String == KeychainStore.userKeyAccount)
        #expect(addAttrs[kSecAttrAccessGroup as String] as? String == "T7976FL2LP.io.damao.realcoffee.shared")
        #expect(addAttrs[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #expect(addAttrs[kSecValueData as String] as? Data == Data([0x01, 0x02, 0x03]))
        let accessibleRef = addAttrs[kSecAttrAccessible as String] as! CFString
        #expect((accessibleRef as String) == expectedAccessible)

        let lookup = KeychainLookupQuery(
            service: "io.damao.realcoffee.vault",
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

    @Test
    func userKeySaveUsesAccessControlMatchingPasscodeFallback() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)

        try store.saveUserKey(Data([1]), allowDevicePasscodeFallback: false)
        #expect(backend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl == .biometryCurrentSet)

        try store.saveUserKey(Data([1]), allowDevicePasscodeFallback: true)
        #expect(
            backend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSetOrDevicePasscode
        )
    }

    @Test
    func accessControlFlagsMatchPasscodeFallbackSetting() {
        #expect(KeychainAccessControl.biometryCurrentSet.flags == [.biometryCurrentSet])
        #expect(
            KeychainAccessControl.biometryCurrentSetOrDevicePasscode.flags
                == [.biometryCurrentSet, .or, .devicePasscode]
        )
    }

    @Test
    func securityBackendAccessControlItemOmitsPlainAccessible() throws {
        let backend = SecurityKeychainBackend()
        for control in [KeychainAccessControl.biometryCurrentSet, .biometryCurrentSetOrDevicePasscode] {
            let request = KeychainWriteRequest(
                service: "io.damao.realcoffee.vault",
                account: KeychainStore.userKeyAccount,
                accessGroup: "T7976FL2LP.io.damao.realcoffee.shared",
                accessible: expectedAccessible,
                accessControl: control,
                data: Data([0x01])
            )
            let attrs = try backend.makeAddAttributes(for: request, includeDataProtection: true)
            #expect(attrs[kSecAttrAccessible as String] == nil)
            let object = try #require(attrs[kSecAttrAccessControl as String])
            #expect(CFGetTypeID(object as CFTypeRef) == SecAccessControlGetTypeID())
            #expect(attrs[kSecUseDataProtectionKeychain as String] as? Bool == true)
        }

        let plain = KeychainWriteRequest(
            service: "io.damao.realcoffee.vault",
            account: KeychainStore.sessionTokensAccount,
            accessGroup: nil,
            accessible: expectedAccessible,
            data: Data([0x01])
        )
        let plainAttrs = try backend.makeAddAttributes(for: plain, includeDataProtection: true)
        #expect(plainAttrs[kSecAttrAccessControl as String] == nil)
        #expect(plainAttrs[kSecAttrAccessible as String] != nil)
    }

    @Test
    func securityBackendAuthenticatedReadCarriesContextAndReason() throws {
        let backend = SecurityKeychainBackend()
        let lookup = KeychainLookupQuery(
            service: "io.damao.realcoffee.vault",
            account: KeychainStore.userKeyAccount,
            accessGroup: "T7976FL2LP.io.damao.realcoffee.shared"
        )
        let query = backend.makeAuthenticatedLoadQuery(
            for: lookup,
            reason: KeychainStore.userKeyUnlockReason,
            includeDataProtection: true
        )
        let context = try #require(query[kSecUseAuthenticationContext as String] as? LAContext)
        #expect(context.localizedReason == KeychainStore.userKeyUnlockReason)
        #expect(context.interactionNotAllowed == false)
        #expect(query[kSecReturnData as String] as? Bool == true)
    }

    @Test
    func securityBackendExistenceQueryReturnsNoDataAndForbidsInteraction() throws {
        let backend = SecurityKeychainBackend()
        let lookup = KeychainLookupQuery(
            service: "io.damao.realcoffee.vault",
            account: KeychainStore.userKeyAccount,
            accessGroup: nil
        )
        let query = backend.makeExistenceQuery(for: lookup, includeDataProtection: true)
        #expect(query[kSecReturnData as String] == nil)
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
        let context = try #require(query[kSecUseAuthenticationContext as String] as? LAContext)
        #expect(context.interactionNotAllowed)
    }

    @Test(arguments: [true, false])
    func securityBackendBiometryOnlyReadForbidsInteractionAndReturnsData(includeDataProtection: Bool) throws {
        let backend = SecurityKeychainBackend()
        let lookup = KeychainLookupQuery(
            service: "io.damao.realcoffee.vault",
            account: KeychainStore.userKeyAccount,
            accessGroup: "T7976FL2LP.io.damao.realcoffee.shared"
        )
        let evaluatedContext = LAContext()
        let query = backend.makeBiometryOnlyLoadQuery(
            for: lookup,
            context: evaluatedContext,
            includeDataProtection: includeDataProtection
        )
        let context = try #require(query[kSecUseAuthenticationContext as String] as? LAContext)
        #expect(context === evaluatedContext)
        #expect(context.interactionNotAllowed)
        #expect(query[kSecReturnData as String] as? Bool == true)
        #expect(query[kSecReturnAttributes as String] == nil)
        #expect(query[kSecAttrAccessControl as String] == nil)
        #expect(query[kSecAttrAccount as String] as? String == KeychainStore.userKeyAccount)
        #expect(query[kSecAttrAccessGroup as String] as? String == "T7976FL2LP.io.damao.realcoffee.shared")
        #expect((query[kSecUseDataProtectionKeychain as String] as? Bool ?? false) == includeDataProtection)
    }

    @Test
    func localAuthenticationErrorsMapToBiometricErrors() {
        func mapped(_ code: LAError.Code) -> BiometricAuthError {
            LocalAuthenticationBiometricAuthenticator.mapError(
                NSError(domain: LAError.errorDomain, code: code.rawValue)
            )
        }
        #expect(mapped(.userFallback) == .userFallback)
        #expect(mapped(.userCancel) == .cancelled)
        #expect(mapped(.systemCancel) == .cancelled)
        if case .unavailable = mapped(.biometryNotEnrolled) {
        } else {
            Issue.record("expected biometryNotEnrolled to map to unavailable")
        }
        if case .failed = mapped(.authenticationFailed) {
        } else {
            Issue.record("expected authenticationFailed to map to failed")
        }
    }

    @Test(arguments: [false, true])
    func biometryOnlyUserKeyReadNeverUsesThePromptingRead(allowDevicePasscodeFallback: Bool) throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)
        try store.saveUserKey(Data([7, 8, 9]), allowDevicePasscodeFallback: allowDevicePasscodeFallback)

        #expect(try store.loadUserKeyWithBiometricsOnly(reason: "Confirm reveal") == Data([7, 8, 9]))
        #expect(backend.biometryOnlyLoadReasons == ["Confirm reveal"])

        backend.biometryOnlyGate = { throw KeychainStoreError.osStatus(errSecInteractionNotAllowed) }
        #expect(throws: KeychainStoreError.osStatus(errSecInteractionNotAllowed)) {
            try store.loadUserKeyWithBiometricsOnly(reason: "Confirm reveal")
        }

        backend.biometryOnlyGate = { throw BiometricAuthError.userFallback }
        #expect(throws: BiometricAuthError.userFallback) {
            try store.loadUserKeyWithBiometricsOnly(reason: "Confirm reveal")
        }

        backend.biometryOnlyGate = { throw KeychainStoreError.osStatus(errSecUserCanceled) }
        #expect(throws: BiometricAuthError.cancelled) {
            try store.loadUserKeyWithBiometricsOnly(reason: "Confirm reveal")
        }

        #expect(backend.biometryOnlyLoadReasons.count == 4)
        #expect(backend.authenticatedLoadReasons.isEmpty)
        #expect(backend.plainLoadHistory.isEmpty)
        #expect(backend.deleteHistory.isEmpty)
        #expect(backend.writeHistory.count == 1)
    }

    @Test
    func userKeyReadAndExistenceUseDedicatedBackendCalls() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)
        try store.saveUserKey(Data([7, 8, 9]))

        #expect(try store.hasUserKey())
        #expect(backend.existsHistory.count == 1)
        #expect(backend.authenticatedLoadReasons.isEmpty)

        #expect(try store.loadUserKey() == Data([7, 8, 9]))
        #expect(backend.authenticatedLoadReasons == [KeychainStore.userKeyUnlockReason])
        #expect(backend.plainLoadHistory.isEmpty)
    }

    @Test
    func userKeyReadMapsKeychainStatusesToBiometricErrors() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)
        try store.saveUserKey(Data([1]))

        backend.authenticatedLoadError = KeychainStoreError.osStatus(errSecUserCanceled)
        #expect(throws: BiometricAuthError.cancelled) { try store.loadUserKey() }

        backend.authenticatedLoadError = KeychainStoreError.osStatus(errSecAuthFailed)
        #expect(throws: BiometricAuthError.failed("Biometric authentication failed.")) { try store.loadUserKey() }

        backend.authenticatedLoadError = KeychainStoreError.osStatus(errSecNotAvailable)
        #expect(throws: BiometricAuthError.unavailable("Biometric authentication is unavailable.")) {
            try store.loadUserKey()
        }

        backend.authenticatedLoadError = KeychainStoreError.osStatus(errSecInteractionNotAllowed)
        #expect(throws: KeychainStoreError.interactionNotAllowed) { try store.loadUserKey() }

        backend.authenticatedLoadError = KeychainStoreError.osStatus(errSecIO)
        #expect(throws: KeychainStoreError.osStatus(errSecIO)) { try store.loadUserKey() }

        backend.authenticatedLoadError = nil
        backend.invalidatedOnRead = true
        #expect(try store.loadUserKey() == nil)
    }

    @Test
    func legacyUnprotectedUserKeyIsRemovedAndProtectedKeyIsKept() throws {
        let backend = MockKeychainBackend()
        let store = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)
        let legacy = KeychainWriteRequest(
            service: "io.damao.realcoffee.test",
            account: KeychainStore.userKeyAccount,
            accessGroup: nil,
            accessible: expectedAccessible,
            data: Data([5])
        )
        backend.seedLegacyUnprotectedItem(legacy)
        #expect(try store.hasUserKey())

        #expect(try store.removeLegacyUserKeyIfUnprotected())
        #expect(!(try store.hasUserKey()))

        #expect(!(try store.removeLegacyUserKeyIfUnprotected()))

        try store.saveUserKey(Data([5]))
        #expect(!(try store.removeLegacyUserKeyIfUnprotected()))
        #expect(try store.hasUserKey())
    }
}

final class UserKeyMutationLockTests {
    @Test
    func secondAcquirerBlocksUntilFirstReleases() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-lock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let lock = UserKeyMutationLock(directory: directory)
        let events = LockEventLog()

        let whileFirstHolds = try await BlockingWork.run { () -> [String] in
            let holding = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let finished = DispatchGroup()

            finished.enter()
            DispatchQueue.global().async {
                try? lock.withLock {
                    events.append("first-acquired")
                    holding.signal()
                    release.wait()
                    events.append("first-released")
                }
                finished.leave()
            }
            holding.wait()

            finished.enter()
            DispatchQueue.global().async {
                try? lock.withLock {
                    events.append("second-acquired")
                }
                finished.leave()
            }
            Thread.sleep(forTimeInterval: 0.3)
            let snapshot = events.snapshot

            release.signal()
            finished.wait()
            return snapshot
        }

        #expect(whileFirstHolds == ["first-acquired"])
        #expect(events.snapshot == ["first-acquired", "first-released", "second-acquired"])
    }
}

private final class LockEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func append(_ event: String) {
        lock.withLock { events.append(event) }
    }

    var snapshot: [String] {
        lock.withLock { events }
    }
}
