import Foundation
import Observation

public typealias VaultStatus = FfiVaultStatus

public enum VaultStoreError: Error, Sendable, Equatable {
    case notSignedIn
    case biometricsDisabled
    case missingBiometricKey
    case syncAlreadyInProgress
}

private struct StoredFrecencyEntry: Codable {
    let useCount: UInt32
    let lastUsedUnixSecs: Int64
}

private struct UnlockedSnapshot: Sendable {
    let items: [FfiVaultItem]
    let deletedItems: [FfiVaultItem]
    let folders: [FfiVaultFolder]
    let profile: FfiVaultProfile?
    let lastSyncAt: Date?
    let watchtowerReport: FfiWatchtowerReport
}

@MainActor
@Observable
public final class VaultStore {
    public typealias EngineFactory = @Sendable (String, String, String, String) throws -> any FfiVaultEngineProtocol

    private enum DefaultsKey {
        static let biometricUnlockEnabled = "realcoffee.biometricUnlockEnabled"
        static let allowDevicePasscodeFallback = "realcoffee.allowDevicePasscodeFallback"
        static let idleAutoLockTimeoutSeconds = "realcoffee.idleAutoLockTimeoutSeconds"
        static let clipboardClearTimeoutSeconds = "realcoffee.clipboardClearTimeoutSeconds"
        static let autoCopyTotp = "realcoffee.autoCopyTotp"
        static let frecencyMap = "realcoffee.frecencyMap"
    }

    public static let defaultIdleAutoLockTimeoutSeconds: TimeInterval = 300

    public private(set) var status: VaultStatus = .signedOut
    public private(set) var items: [FfiVaultItem] = []
    public private(set) var deletedItems: [FfiVaultItem] = []
    public private(set) var folders: [FfiVaultFolder] = []
    public private(set) var profile: FfiVaultProfile?
    public private(set) var lastSyncAt: Date?
    public private(set) var syncInProgress: Bool = false
    public private(set) var watchtowerReport: FfiWatchtowerReport?
    public private(set) var frecency: [String: FfiFrecencyEntry] = [:]
    public private(set) var baseUrl: String?
    public private(set) var email: String?
    public private(set) var hasBiometricKeyStored: Bool = false

    public var isBiometricUnlockEnabled: Bool {
        didSet {
            userDefaults?.set(isBiometricUnlockEnabled, forKey: DefaultsKey.biometricUnlockEnabled)
            guard oldValue != isBiometricUnlockEnabled else {
                return
            }
            advanceBiometricKeyGeneration()
            if isBiometricUnlockEnabled {
                storeBiometricKeyIfUnlocked()
            } else {
                discardStoredBiometricKey()
            }
        }
    }

    public var allowDevicePasscodeFallback: Bool {
        didSet {
            userDefaults?.set(allowDevicePasscodeFallback, forKey: DefaultsKey.allowDevicePasscodeFallback)
            guard oldValue != allowDevicePasscodeFallback, isBiometricUnlockEnabled else {
                return
            }
            advanceBiometricKeyGeneration()
            if status == .unlocked {
                storeBiometricKeyIfUnlocked()
            } else {
                discardStoredBiometricKey()
            }
        }
    }

    public var idleAutoLockTimeoutSeconds: TimeInterval {
        didSet {
            userDefaults?.set(idleAutoLockTimeoutSeconds, forKey: DefaultsKey.idleAutoLockTimeoutSeconds)
            if status == .unlocked {
                scheduleIdleAutoLockTimer()
            }
        }
    }

    public var clipboardClearTimeoutSeconds: TimeInterval {
        didSet {
            clipboardService.clearTimeoutSeconds = clipboardClearTimeoutSeconds
            userDefaults?.set(clipboardClearTimeoutSeconds, forKey: DefaultsKey.clipboardClearTimeoutSeconds)
        }
    }

    public var autoCopyTotp: Bool {
        didSet {
            userDefaults?.set(autoCopyTotp, forKey: DefaultsKey.autoCopyTotp)
        }
    }

    public var canUnlockWithBiometrics: Bool {
        status == .locked
            && isBiometricUnlockEnabled
            && hasBiometricKeyStored
            && biometricAuthenticator.isBiometricAvailable(
                allowDevicePasscodeFallback: allowDevicePasscodeFallback
            )
    }

    public let environment: AppEnvironment
    public let keychainStore: KeychainStore
    public let biometricAuthenticator: any BiometricAuthenticator
    public let clipboardService: ClipboardService
    public let credentialIdentitySyncService: CredentialIdentitySyncService

    private let userDefaults: UserDefaults?
    private let engineFactory: EngineFactory
    private var engine: (any FfiVaultEngineProtocol)?
    private var activeEngineBaseUrl: String?
    private var idleLockTask: Task<Void, Never>?
    private var sessionEpoch: UInt64 = 0
    private var biometricKeyGeneration: UInt64 = 0
    private let biometricKeyExecutor = BiometricKeyExecutor()

    private var userKeyLock: UserKeyMutationLock {
        UserKeyMutationLock(directory: environment.storagePaths.baseDirectory)
    }

    public init(
        environment: AppEnvironment,
        keychainStore: KeychainStore,
        biometricAuthenticator: any BiometricAuthenticator = LocalAuthenticationBiometricAuthenticator(),
        clipboardService: ClipboardService? = nil,
        userDefaults: UserDefaults? = nil,
        engine: (any FfiVaultEngineProtocol)? = nil,
        engineFactory: @escaping EngineFactory = { dbPath, baseUrl, deviceId, deviceName in
            try RealCoffeeCore.openEngine(
                dbPath: dbPath,
                baseUrl: baseUrl,
                deviceId: deviceId,
                deviceName: deviceName
            )
        },
        credentialIdentitySyncService: CredentialIdentitySyncService = CredentialIdentitySyncService()
    ) {
        self.environment = environment
        self.keychainStore = keychainStore
        self.biometricAuthenticator = biometricAuthenticator
        self.userDefaults = userDefaults
        self.engine = engine
        self.engineFactory = engineFactory
        self.credentialIdentitySyncService = credentialIdentitySyncService

        let storedBiometricEnabled = userDefaults?.object(forKey: DefaultsKey.biometricUnlockEnabled) as? Bool
        let storedPasscodeFallback = userDefaults?.object(forKey: DefaultsKey.allowDevicePasscodeFallback) as? Bool
        let storedIdleTimeout = userDefaults?.object(forKey: DefaultsKey.idleAutoLockTimeoutSeconds) as? TimeInterval
        let storedClipboardTimeout = userDefaults?.object(forKey: DefaultsKey.clipboardClearTimeoutSeconds) as? TimeInterval
        let storedAutoCopyTotp = userDefaults?.object(forKey: DefaultsKey.autoCopyTotp) as? Bool

        let resolvedClipboardTimeout = storedClipboardTimeout
            ?? clipboardService?.clearTimeoutSeconds
            ?? ClipboardService.defaultClearTimeoutSeconds

        self.clipboardService = clipboardService ?? ClipboardService(clearTimeoutSeconds: resolvedClipboardTimeout)
        self.clipboardService.clearTimeoutSeconds = resolvedClipboardTimeout

        self.isBiometricUnlockEnabled = storedBiometricEnabled ?? true
        self.allowDevicePasscodeFallback = storedPasscodeFallback ?? true
        self.idleAutoLockTimeoutSeconds = storedIdleTimeout ?? Self.defaultIdleAutoLockTimeoutSeconds
        self.clipboardClearTimeoutSeconds = resolvedClipboardTimeout
        self.autoCopyTotp = storedAutoCopyTotp ?? true

        if let data = userDefaults?.data(forKey: DefaultsKey.frecencyMap),
           let decoded = try? JSONDecoder().decode([String: StoredFrecencyEntry].self, from: data) {
            self.frecency = decoded.mapValues {
                FfiFrecencyEntry(useCount: $0.useCount, lastUsedUnixSecs: $0.lastUsedUnixSecs)
            }
        }
    }

    public static func live(
        deviceName: String = AppEnvironment.defaultDeviceName
    ) throws -> VaultStore {
        let environment = try AppEnvironment.live(deviceName: deviceName)
        let keychain = KeychainStore(environment: environment)
        let defaults = environment.sharedUserDefaults()
        return VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: LocalAuthenticationBiometricAuthenticator(),
            clipboardService: ClipboardService(),
            userDefaults: defaults
        )
    }

    public func bootstrap() async throws {
        sessionEpoch &+= 1
        let epoch = sessionEpoch
        let keychain = keychainStore
        let factory = engineFactory
        let dbPath = environment.storagePaths.databaseURL.path
        let deviceName = environment.deviceName
        let preloadedEngine = engine

        let result = try await runDetached { () -> (
            engine: (any FfiVaultEngineProtocol)?,
            metadata: KeychainAccountMetadata?,
            hasUserKey: Bool,
            status: VaultStatus,
            profile: FfiVaultProfile?,
            lastSyncAt: Date?,
            snapshot: UnlockedSnapshot?
        ) in
            let metadata = try keychain.loadAccountMetadata()
            _ = try? keychain.removeLegacyUserKeyIfUnprotected()
            let hasKey = (try? keychain.hasUserKey()) ?? false

            let resolvedEngine: (any FfiVaultEngineProtocol)?
            if let preloadedEngine {
                resolvedEngine = preloadedEngine
            } else if let metadata {
                resolvedEngine = try factory(dbPath, metadata.baseUrl, metadata.deviceId, deviceName)
            } else {
                resolvedEngine = nil
            }

            guard let activeEngine = resolvedEngine else {
                return (nil, metadata, hasKey, .signedOut, nil, nil, nil)
            }

            let status = activeEngine.status()
            if status == .signedOut {
                return (preloadedEngine, metadata, hasKey, .signedOut, nil, nil, nil)
            }

            if (try? activeEngine.exportSessionForKeystore()) == nil,
               let tokens = try? keychain.loadSessionTokens() {
                try? activeEngine.attachSession(tokens: tokens)
            }

            if status == .unlocked {
                let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
                return (activeEngine, metadata, hasKey, .unlocked, snapshot.profile, snapshot.lastSyncAt, snapshot)
            }

            let profile = try activeEngine.profile()
            let lastSyncAt = try Self.lastSyncDate(from: activeEngine)
            return (activeEngine, metadata, hasKey, .locked, profile, lastSyncAt, nil)
        }

        guard epoch == sessionEpoch else {
            return
        }

        engine = result.engine
        activeEngineBaseUrl = result.engine == nil ? nil : result.metadata?.baseUrl
        baseUrl = result.metadata?.baseUrl
        email = result.metadata?.email
        hasBiometricKeyStored = result.hasUserKey
        status = result.status

        if let snapshot = result.snapshot {
            applyUnlockedSnapshot(snapshot)
            await syncCredentialIdentitiesIfUnlocked()
            scheduleIdleAutoLockTimer()
        } else {
            clearDecryptedCollections()
            profile = result.profile
            lastSyncAt = result.lastSyncAt
            cancelIdleAutoLockTimer()
        }
    }

    public func signIn(
        baseUrl: String,
        email: String,
        masterPassword: String,
        twoFactorCode: String? = nil,
        twoFactorProvider: FfiTwoFactorProvider? = nil,
        rememberDevice: Bool = true,
        syncAfterSignIn: Bool = false
    ) async throws -> FfiSignInOutcome {
        let trimmedBaseUrl = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        try environment.storagePaths.ensureDirectoryExists()

        let existingEngine = (activeEngineBaseUrl == nil || activeEngineBaseUrl == trimmedBaseUrl) ? engine : nil
        let factory = engineFactory
        let keychain = keychainStore
        let dbPath = environment.storagePaths.databaseURL.path
        let deviceName = environment.deviceName

        sessionEpoch &+= 1
        let epoch = sessionEpoch

        let result = try await runDetached { () -> (
            engine: any FfiVaultEngineProtocol,
            outcome: FfiSignInOutcome,
            deviceId: String,
            snapshot: UnlockedSnapshot?
        ) in
            let existingMetadata = try keychain.loadAccountMetadata()
            let deviceId = existingMetadata?.deviceId ?? UUID().uuidString
            let activeEngine = try existingEngine ?? factory(dbPath, trimmedBaseUrl, deviceId, deviceName)

            let outcome = try activeEngine.signIn(
                email: normalizedEmail,
                masterPassword: masterPassword,
                twoFactorCodeOpt: twoFactorCode,
                twoFactorProviderOpt: twoFactorProvider,
                remember: rememberDevice
            )

            switch outcome {
            case .twoFactorRequired:
                return (activeEngine, outcome, deviceId, nil)
            case .unlocked:
                let metadata = KeychainAccountMetadata(
                    baseUrl: trimmedBaseUrl,
                    email: normalizedEmail,
                    deviceId: deviceId
                )
                try keychain.saveAccountMetadata(metadata)

                if let tokens = try activeEngine.exportSessionForKeystore() {
                    try keychain.saveSessionTokens(tokens)
                }

                let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
                return (activeEngine, outcome, deviceId, snapshot)
            }
        }

        guard epoch == sessionEpoch else {
            return result.outcome
        }

        if case .unlocked = result.outcome {
            await reconcileBiometricKeyAfterUnlock(engine: result.engine)
            guard epoch == sessionEpoch else {
                return result.outcome
            }
        }

        engine = result.engine
        activeEngineBaseUrl = trimmedBaseUrl
        if case .unlocked = result.outcome {
            self.baseUrl = trimmedBaseUrl
            self.email = normalizedEmail
            self.status = .unlocked
            if let snapshot = result.snapshot {
                applyUnlockedSnapshot(snapshot)
            }
            await syncCredentialIdentitiesIfUnlocked()
            scheduleIdleAutoLockTimer()
            if syncAfterSignIn {
                _ = try await sync()
            }
        }
        return result.outcome
    }

    public func unlockWithPassword(_ masterPassword: String) async throws {
        let activeEngine = try await resolveEngineForSession()
        let keychain = keychainStore
        let epoch = sessionEpoch

        let snapshot = try await runDetached { () -> UnlockedSnapshot in
            try activeEngine.unlockWithPassword(masterPassword: masterPassword)
            try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            return try Self.loadUnlockedSnapshot(from: activeEngine)
        }

        guard epoch == sessionEpoch else {
            return
        }

        await reconcileBiometricKeyAfterUnlock(engine: activeEngine)
        guard epoch == sessionEpoch else {
            return
        }

        status = .unlocked
        applyUnlockedSnapshot(snapshot)
        await syncCredentialIdentitiesIfUnlocked()
        scheduleIdleAutoLockTimer()
    }

    public func unlockWithBiometrics(
        reason: String = "Unlock Real Coffee",
        allowDevicePasscodeFallback: Bool? = nil
    ) async throws {
        let activeEngine = try await resolveEngineForSession()
        guard status != .signedOut else {
            throw FfiError.SignedOut
        }
        guard isBiometricUnlockEnabled else {
            throw VaultStoreError.biometricsDisabled
        }

        let keychain = keychainStore
        let hasKey = try await runDetached {
            try keychain.hasUserKey()
        }
        guard hasKey else {
            hasBiometricKeyStored = false
            throw VaultStoreError.missingBiometricKey
        }

        let epoch = sessionEpoch
        let snapshot: UnlockedSnapshot
        do {
            snapshot = try await runDetached { () -> UnlockedSnapshot in
                guard let userKeyBytes = try keychain.loadUserKey(), !userKeyBytes.isEmpty else {
                    throw VaultStoreError.missingBiometricKey
                }
                try activeEngine.unlockWithUserKey(bytes: userKeyBytes)
                try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
                return try Self.loadUnlockedSnapshot(from: activeEngine)
            }
        } catch VaultStoreError.missingBiometricKey {
            let lock = userKeyLock
            _ = try? await biometricKeyExecutor.enqueue {
                try lock.withLock { try keychain.deleteUserKey() }
            }.value
            hasBiometricKeyStored = false
            throw VaultStoreError.missingBiometricKey
        }

        guard epoch == sessionEpoch else {
            return
        }

        hasBiometricKeyStored = true
        status = .unlocked
        applyUnlockedSnapshot(snapshot)
        await syncCredentialIdentitiesIfUnlocked()
        scheduleIdleAutoLockTimer()
    }

    private func advanceBiometricKeyGeneration() {
        biometricKeyGeneration &+= 1
    }

    private func persistedFlag(_ key: String) -> Bool? {
        userDefaults?.object(forKey: key) as? Bool
    }

    private var effectiveBiometricUnlockEnabled: Bool {
        isBiometricUnlockEnabled && (persistedFlag(DefaultsKey.biometricUnlockEnabled) ?? true)
    }

    private var effectivePasscodeFallback: Bool {
        allowDevicePasscodeFallback && (persistedFlag(DefaultsKey.allowDevicePasscodeFallback) ?? true)
    }

    private func enqueueBiometricKeySave(engine: any FfiVaultEngineProtocol) -> Task<Bool, Error> {
        let keychain = keychainStore
        let lock = userKeyLock
        let defaults = ThreadSafeUserDefaultsBox(userDefaults)
        let passcodeFallback = effectivePasscodeFallback
        return biometricKeyExecutor.enqueue { () -> Bool in
            do {
                return try lock.withLock { () -> Bool in
                    do {
                        let biometricEnabled = defaults.bool(forKey: DefaultsKey.biometricUnlockEnabled) ?? true
                        guard biometricEnabled else {
                            try keychain.deleteUserKey()
                            return false
                        }
                        let persistedFallback = defaults.bool(forKey: DefaultsKey.allowDevicePasscodeFallback) ?? true
                        let keyBytes = try engine.exportUserKeyForKeystore()
                        try keychain.saveUserKey(
                            keyBytes,
                            allowDevicePasscodeFallback: passcodeFallback && persistedFallback
                        )
                        return true
                    } catch {
                        try? keychain.deleteUserKey()
                        return (try? keychain.hasUserKey()) ?? false
                    }
                }
            } catch {
                try? keychain.deleteUserKey()
                return (try? keychain.hasUserKey()) ?? false
            }
        }
    }

    private func enqueueBiometricKeyRefresh() -> Task<Bool, Error> {
        let keychain = keychainStore
        return biometricKeyExecutor.enqueue { () -> Bool in
            (try? keychain.hasUserKey()) ?? false
        }
    }

    private func trackBiometricKeyCompletion(_ task: Task<Bool, Error>) {
        let generation = biometricKeyGeneration
        Task { [weak self] in
            let stored = (try? await task.value) ?? false
            self?.completeBiometricKeyOperation(generation: generation, stored: stored)
        }
    }

    private func completeBiometricKeyOperation(generation: UInt64, stored: Bool) {
        guard generation == biometricKeyGeneration else {
            return
        }
        hasBiometricKeyStored = stored
    }

    private func reconcileBiometricKeyAfterUnlock(engine activeEngine: any FfiVaultEngineProtocol) async {
        let generation = biometricKeyGeneration
        let task = effectiveBiometricUnlockEnabled
            ? enqueueBiometricKeySave(engine: activeEngine)
            : enqueueBiometricKeyRefresh()
        let stored = (try? await task.value) ?? false
        completeBiometricKeyOperation(generation: generation, stored: stored)
    }

    private func storeBiometricKeyIfUnlocked() {
        guard status == .unlocked, let activeEngine = engine else {
            return
        }
        trackBiometricKeyCompletion(enqueueBiometricKeySave(engine: activeEngine))
    }

    private func discardStoredBiometricKey() {
        hasBiometricKeyStored = false
        let keychain = keychainStore
        let lock = userKeyLock
        _ = biometricKeyExecutor.enqueue {
            try lock.withLock { try keychain.deleteUserKey() }
        }
    }

    func settleBiometricKeyOperations() async {
        await biometricKeyExecutor.settle()
    }

    public func lock() async throws {
        cancelIdleAutoLockTimer()
        sessionEpoch &+= 1
        advanceBiometricKeyGeneration()
        trackBiometricKeyCompletion(enqueueBiometricKeyRefresh())
        clearDecryptedCollections()

        guard let activeEngine = engine, status != .signedOut else {
            status = .signedOut
            return
        }

        status = .locked
        try await runDetached {
            try activeEngine.lock()
        }
    }

    public func signOut() async throws {
        cancelIdleAutoLockTimer()
        sessionEpoch &+= 1
        advanceBiometricKeyGeneration()

        let activeEngine = engine
        engine = nil
        activeEngineBaseUrl = nil
        status = .signedOut
        clearDecryptedCollections()
        profile = nil
        lastSyncAt = nil
        syncInProgress = false
        frecency = [:]
        baseUrl = nil
        email = nil
        hasBiometricKeyStored = false
        userDefaults?.removeObject(forKey: DefaultsKey.frecencyMap)

        let keychain = keychainStore
        let lock = userKeyLock
        try await biometricKeyExecutor.enqueue {
            if let activeEngine {
                try activeEngine.signOut()
            }
            try lock.withLock { try keychain.clearAll() }
        }.value
        await clearCredentialIdentities()
    }

    @discardableResult
    public func sync() async throws -> FfiSyncSummary {
        guard !syncInProgress else {
            throw VaultStoreError.syncAlreadyInProgress
        }
        let activeEngine = try await resolveEngineForSession()
        guard status != .signedOut else {
            throw FfiError.SignedOut
        }

        syncInProgress = true
        defer { syncInProgress = false }

        let epoch = sessionEpoch
        let keychain = keychainStore
        let result = try await runDetached { () -> (
            summary: FfiSyncSummary,
            profile: FfiVaultProfile?,
            lastSyncAt: Date?,
            snapshot: UnlockedSnapshot?
        ) in
            try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            let summary = try activeEngine.sync()
            if let refreshedTokens = try activeEngine.exportSessionForKeystore() {
                try keychain.saveSessionTokens(refreshedTokens)
            }
            if activeEngine.status() == .unlocked {
                let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
                return (summary, snapshot.profile, snapshot.lastSyncAt, snapshot)
            }
            let profile = try activeEngine.profile()
            let lastSyncAt = try Self.lastSyncDate(from: activeEngine)
            return (summary, profile, lastSyncAt, nil)
        }

        guard epoch == sessionEpoch else {
            return result.summary
        }

        profile = result.profile
        lastSyncAt = result.lastSyncAt
        if let snapshot = result.snapshot, status == .unlocked {
            applyUnlockedSnapshot(snapshot)
            await syncCredentialIdentitiesIfUnlocked()
            recordUserActivity()
        }
        return result.summary
    }

    @discardableResult
    public func createItem(_ item: NewFfiVaultItem) async throws -> FfiVaultItem {
        try await mutateVault { try $0.createItem(item: item) }
    }

    @discardableResult
    public func updateItem(_ item: FfiVaultItem) async throws -> FfiVaultItem {
        try await mutateVault { try $0.updateItem(item: item) }
    }

    public func softDeleteItem(id: String) async throws {
        try await mutateVault { try $0.softDeleteItem(id: id) }
    }

    @discardableResult
    public func restoreItem(id: String) async throws -> FfiVaultItem {
        try await mutateVault { try $0.restoreItem(id: id) }
    }

    public func deleteItem(id: String) async throws {
        try await mutateVault { try $0.deleteItem(id: id) }
    }

    @discardableResult
    public func createFolder(name: String) async throws -> FfiVaultFolder {
        try await mutateVault { try $0.createFolder(name: name) }
    }

    public func listPasskeys(
        rpId: String,
        allowCredentialIds: [Data] = []
    ) async throws -> [FfiVaultPasskeyEntry] {
        let activeEngine = try requireUnlockedEngine()
        return try await runDetached {
            try activeEngine.listPasskeysForRp(
                rpId: rpId,
                allowCredentialIds: allowCredentialIds
            )
        }
    }

    @discardableResult
    public func createPasskey(_ request: FfiCreatePasskeyRequest) async throws -> FfiCreatePasskeyOutcome {
        try await mutateVault { try $0.createPasskey(request: request) }
    }

    @discardableResult
    public func assertPasskey(_ request: FfiAssertPasskeyRequest) async throws -> FfiAssertPasskeyOutcome {
        try await mutateVault { try $0.assertPasskey(request: request) }
    }

    private func mutateVault<T: Sendable>(
        _ operation: @escaping @Sendable (any FfiVaultEngineProtocol) throws -> T
    ) async throws -> T {
        let activeEngine = try requireUnlockedEngine()
        let epoch = sessionEpoch
        let keychain = keychainStore

        let result = try await runDetached { () -> (value: T, snapshot: UnlockedSnapshot) in
            try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            let value = try operation(activeEngine)
            if let refreshedTokens = try activeEngine.exportSessionForKeystore() {
                try keychain.saveSessionTokens(refreshedTokens)
            }
            let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
            return (value, snapshot)
        }

        if epoch == sessionEpoch && status == .unlocked {
            applyUnlockedSnapshot(result.snapshot)
            await syncCredentialIdentitiesIfUnlocked()
            recordUserActivity()
        }
        return result.value
    }

    @discardableResult
    public func createApiKeyNote(_ spec: NewFfiApiKeyNote) async throws -> FfiVaultItem {
        let newItem = try RealCoffeeCore.buildApiKeyItem(spec)
        return try await createItem(newItem)
    }

    public func isApiKeyNote(_ item: FfiVaultItem) -> Bool {
        RealCoffeeCore.isApiKeyNote(item)
    }

    public func extractApiKeyNote(_ item: FfiVaultItem) -> FfiApiKeyNote? {
        RealCoffeeCore.extractApiKeyNote(item)
    }

    public func search(
        query: String,
        contextUri: String? = nil,
        includeDeleted: Bool = false,
        now: Date = .now
    ) -> [FfiSearchHit] {
        guard status == .unlocked else {
            return []
        }
        let sourceItems = includeDeleted ? (items + deletedItems) : items
        let options = FfiSearchOptions(
            query: query,
            contextUri: contextUri,
            folders: folders,
            frecency: frecency,
            nowUnixSecs: Int64(now.timeIntervalSince1970),
            defaultUriMatchMode: .baseDomain,
            includeDeleted: includeDeleted
        )
        return RealCoffeeCore.searchItemsWithOptions(sourceItems, options: options)
    }

    public func recordUsage(for itemId: String, at date: Date = .now) {
        let existing = frecency[itemId]
        let nextCount = (existing?.useCount ?? 0) &+ 1
        frecency[itemId] = FfiFrecencyEntry(
            useCount: nextCount,
            lastUsedUnixSecs: Int64(date.timeIntervalSince1970)
        )
        persistFrecency()
        recordUserActivity()
    }

    public func totpCode(for item: FfiVaultItem, timestampSecs: UInt64? = nil) throws -> FfiTotpCode? {
        guard let rawSecret = item.login?.totp?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawSecret.isEmpty
        else {
            return nil
        }
        if let timestampSecs {
            return try RealCoffeeCore.generateTotp(secret: rawSecret, timestampSecs: timestampSecs)
        }
        return try RealCoffeeCore.generateTotpNow(secret: rawSecret)
    }

    @discardableResult
    public func copySensitive(_ value: String, forItemId itemId: String? = nil) -> Int {
        if let itemId {
            recordUsage(for: itemId)
        } else {
            recordUserActivity()
        }
        return clipboardService.copySensitive(value, timeoutSeconds: clipboardClearTimeoutSeconds)
    }

    @discardableResult
    public func copyTotp(for item: FfiVaultItem, timestampSecs: UInt64? = nil) throws -> FfiTotpCode? {
        guard let code = try totpCode(for: item, timestampSecs: timestampSecs) else {
            return nil
        }
        _ = copySensitive(code.code, forItemId: item.id)
        return code
    }

    @discardableResult
    public func copyTotpIfEnabled(for item: FfiVaultItem, timestampSecs: UInt64? = nil) throws -> FfiTotpCode? {
        guard autoCopyTotp else {
            return nil
        }
        return try copyTotp(for: item, timestampSecs: timestampSecs)
    }

    public func recordUserActivity() {
        guard status == .unlocked else {
            return
        }
        scheduleIdleAutoLockTimer()
    }

    private func syncCredentialIdentitiesIfUnlocked() async {
        guard status == .unlocked else {
            return
        }
        try? await credentialIdentitySyncService.sync(items: items, frecency: frecency)
    }

    private func clearCredentialIdentities() async {
        try? await credentialIdentitySyncService.clearAll()
    }

    private func scheduleIdleAutoLockTimer() {
        cancelIdleAutoLockTimer()
        let timeout = idleAutoLockTimeoutSeconds
        guard status == .unlocked, timeout > 0 else {
            return
        }
        idleLockTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            try? await self?.lock()
        }
    }

    private func cancelIdleAutoLockTimer() {
        idleLockTask?.cancel()
        idleLockTask = nil
    }

    private func applyUnlockedSnapshot(_ snapshot: UnlockedSnapshot) {
        items = snapshot.items
        deletedItems = snapshot.deletedItems
        folders = snapshot.folders
        profile = snapshot.profile
        lastSyncAt = snapshot.lastSyncAt
        watchtowerReport = snapshot.watchtowerReport
    }

    private func clearDecryptedCollections() {
        items = []
        deletedItems = []
        folders = []
        watchtowerReport = nil
    }

    private func persistFrecency() {
        guard let userDefaults else {
            return
        }
        let encodedMap = frecency.mapValues {
            StoredFrecencyEntry(useCount: $0.useCount, lastUsedUnixSecs: $0.lastUsedUnixSecs)
        }
        if let data = try? JSONEncoder().encode(encodedMap) {
            userDefaults.set(data, forKey: DefaultsKey.frecencyMap)
        }
    }

    private func resolveEngineForSession() async throws -> any FfiVaultEngineProtocol {
        if let existing = engine {
            if status == .signedOut {
                status = existing.status()
            }
            return existing
        }
        let keychain = keychainStore
        let factory = engineFactory
        let dbPath = environment.storagePaths.databaseURL.path
        let deviceName = environment.deviceName

        let resolved = try await runDetached { () -> (engine: any FfiVaultEngineProtocol, metadata: KeychainAccountMetadata) in
            guard let metadata = try keychain.loadAccountMetadata() else {
                throw FfiError.SignedOut
            }
            let opened = try factory(dbPath, metadata.baseUrl, metadata.deviceId, deviceName)
            if opened.status() == .signedOut {
                throw FfiError.SignedOut
            }
            return (opened, metadata)
        }

        engine = resolved.engine
        activeEngineBaseUrl = resolved.metadata.baseUrl
        baseUrl = resolved.metadata.baseUrl
        email = resolved.metadata.email
        if status == .signedOut {
            status = resolved.engine.status()
        }
        return resolved.engine
    }

    private func requireUnlockedEngine() throws -> any FfiVaultEngineProtocol {
        switch status {
        case .signedOut:
            throw FfiError.SignedOut
        case .locked:
            throw FfiError.VaultLocked
        case .unlocked:
            guard let engine else {
                throw FfiError.SignedOut
            }
            return engine
        }
    }

    private func runDetached<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await Task.detached(priority: .userInitiated) {
            try operation()
        }.value
    }

    private nonisolated static func ensureSessionAttached(
        on engine: any FfiVaultEngineProtocol,
        keychain: KeychainStore
    ) throws {
        if (try? engine.exportSessionForKeystore()) == nil,
           let tokens = try keychain.loadSessionTokens() {
            try engine.attachSession(tokens: tokens)
        }
    }

    private nonisolated static func lastSyncDate(from engine: any FfiVaultEngineProtocol) throws -> Date? {
        guard let ms = try engine.lastSyncAtMs() else {
            return nil
        }
        return Date(timeIntervalSince1970: Double(ms) / 1000.0)
    }

    private nonisolated static func loadUnlockedSnapshot(
        from engine: any FfiVaultEngineProtocol
    ) throws -> UnlockedSnapshot {
        let allItems = try engine.listAllItems()
        let activeItems = allItems.filter { $0.deletedDate == nil }
        let trashedItems = allItems.filter { $0.deletedDate != nil }
        let folders = try engine.listFolders()
        let profile = try engine.profile()
        let lastSync = try lastSyncDate(from: engine)
        let report = RealCoffeeCore.analyzeVault(activeItems)
        return UnlockedSnapshot(
            items: activeItems,
            deletedItems: trashedItems,
            folders: folders,
            profile: profile,
            lastSyncAt: lastSync,
            watchtowerReport: report
        )
    }
}
