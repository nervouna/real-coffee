import CoreGraphics
import Foundation
import Observation

public typealias VaultStatus = FfiVaultStatus

public extension FfiVaultEngineProtocol {
    func updateEditedItem(
        item: FfiVaultItem,
        fieldSources: [UInt32?],
        uriSources: [UInt32?],
        expectedEpoch: UInt64?
    ) throws -> FfiVaultItem {
        throw FfiError.InvalidInput(message: "This engine does not support editor updates.")
    }

    func syncTrash(expectedEpoch: UInt64) throws -> FfiSyncSummary {
        throw FfiError.Conflict(message: "Checked trash refresh is unavailable.")
    }

    func hasTrashSession() -> Bool { false }

    func trashedItemIds(expectedEpoch: UInt64) throws -> [String] {
        throw FfiError.Conflict(message: "Trash membership unavailable.")
    }

    func deleteTrashedItem(
        id: String, revisionDate: String, deletedDate: String, expectedEpoch: UInt64,
        cancellation: FfiTrashCancellation, authorization: FfiTrashAuthorization
    ) throws -> FfiTrashOutcome {
        throw FfiError.InvalidInput(message: "Checked trash deletion is unavailable.")
    }

    func peerDataVersion() -> Int64? { nil }
    func localChangeCount() -> UInt64? { nil }

    func folderMemberVersions(folderId: String, expectedEpoch: UInt64) throws -> [Data] {
        throw FfiError.Conflict(message: "folder membership unavailable")
    }

    func deleteFolderIfUnchanged(folder: FfiVaultFolder, members: [Data], expectedEpoch: UInt64) throws {
        throw FfiError.Conflict(message: "folder membership unavailable")
    }
}

@MainActor
public struct LiveVaultStore {
    public let store: VaultStore
    public let configurationFailure: String?
}

public enum VaultStoreError: Error, Sendable, Equatable {
    case notSignedIn
    case biometricsDisabled
    case missingBiometricKey
    case syncAlreadyInProgress
}

public struct VaultStoreClock: Sendable {
    public let now: @Sendable () -> Date
    public let sleep: @Sendable (Duration) async throws -> Void

    public init(
        now: @escaping @Sendable () -> Date,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.now = now
        self.sleep = sleep
    }

    public static let live = VaultStoreClock(
        now: { Date() },
        sleep: { try await Task.sleep(for: $0) }
    )
}

private struct StoredFrecencyEntry: Codable {
    let useCount: UInt32
    let lastUsedUnixSecs: Int64
}

private struct CapturedEngine: Sendable {
    let engine: any FfiVaultEngineProtocol
    let engineSessionEpoch: UInt64

    func requireDestination(_ id: String?) throws {
        guard let id else { return }
        guard let stored = try? engine.getFolder(id: id), stored.id.utf8.elementsEqual(id.utf8) else {
            throw FfiError.Conflict(message: "Folder unavailable. Sync the vault and choose a destination.")
        }
    }
}

private struct PendingTrashMove {
    enum Kind {
        case moveToTrash(deletedDate: String)
        case restore
        case purge
    }

    let token: UInt64
    let epoch: UInt64
    let id: String
    let kind: Kind
}

@MainActor
@Observable
private final class TrashMoveTail {
    let done: Task<Void, Never>
    var isPending = true

    init(done: Task<Void, Never>) {
        self.done = done
    }
}

private struct PublishedItemIdentity: Equatable {
    struct Environment: Equatable {
        let generation: UInt64
        let folderGeneration: UInt64
    }

    let generation: UInt64
    let approval: UInt64
    let noteSummary: VaultItemSubtitle.NoteSummary
    let environment: Environment?
    var index: Int
    let inTrash: Bool
}

struct ItemReadWitness: Equatable, Sendable {
    let engine: ObjectIdentifier
    let engineEpoch: UInt64
    let peerVersion: Int64
    let localChanges: UInt64

    init?(engine: any FfiVaultEngineProtocol) {
        guard let epoch = try? engine.sessionEpoch(), let version = engine.peerDataVersion(),
              let changes = engine.localChangeCount() else { return nil }
        self.engine = ObjectIdentifier(engine)
        engineEpoch = epoch
        peerVersion = version
        localChanges = changes
    }

    func hasOneLocalChange(since previous: Self) -> Bool {
        guard engine == previous.engine, engineEpoch == previous.engineEpoch,
              peerVersion == previous.peerVersion, localChanges > previous.localChanges
        else { return false }
        return localChanges - previous.localChanges == 1
    }
}

private struct ChangedPrivateKeySource: Error {}

private final class ItemReadClock: @unchecked Sendable {
    private let lock = NSLock()
    private var stamp: UInt64 = 0

    func read(
        from engine: any FfiVaultEngineProtocol
    ) throws -> (stamp: UInt64, items: [FfiVaultItem], witness: ItemReadWitness?) {
        try lock.withLock {
            let before = ItemReadWitness(engine: engine)
            let items = try engine.listAllItems()
            let after = ItemReadWitness(engine: engine)
            let witness = before == after ? before : nil
            stamp &+= 1
            return (stamp, items, witness)
        }
    }
}

struct UnlockedSnapshot: Sendable {
    let itemsStamp: UInt64
    let witness: ItemReadWitness?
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
        static let showWebsiteIcons = "realcoffee.showWebsiteIcons"
        static let frecencyMap = "realcoffee.frecencyMap"
        static let legacyItemUseCounts = "realcoffee.itemUseCounts"
        static let biometricKeyPolicySignature = "realcoffee.biometricKeyPolicySignature"
    }

    public static let defaultIdleAutoLockTimeoutSeconds: TimeInterval = 300
    public static let automaticSyncInterval: Duration = .seconds(30 * 60)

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
    public private(set) var idleTimerResetCount: Int = 0

    public var isBiometricUnlockEnabled: Bool {
        didSet {
            guard !isApplyingSharedPolicy else {
                return
            }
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
            crossProcessNotifier?.post(.policyChanged, origin: signalOrigin)
        }
    }

    public var allowDevicePasscodeFallback: Bool {
        didSet {
            guard !isApplyingSharedPolicy else {
                return
            }
            userDefaults?.set(allowDevicePasscodeFallback, forKey: DefaultsKey.allowDevicePasscodeFallback)
            guard oldValue != allowDevicePasscodeFallback else {
                return
            }
            if isBiometricUnlockEnabled {
                advanceBiometricKeyGeneration()
                reconcileBiometricKeyWithPolicy()
            }
            crossProcessNotifier?.post(.policyChanged, origin: signalOrigin)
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

    public var automaticSyncEnabled = false {
        didSet {
            guard oldValue != automaticSyncEnabled else {
                return
            }
            armAutomaticSyncTimer()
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

    private struct WebsiteIconPreference: Equatable {
        let enabled: Bool
        let generation: String

        static func read(_ defaults: UserDefaults?) -> Self {
            guard let value = defaults?.object(forKey: DefaultsKey.showWebsiteIcons) else {
                return Self(enabled: true, generation: "initial")
            }
            guard let stored = value as? [String: Any],
                  let enabled = stored["enabled"] as? Bool,
                  let generation = stored["generation"] as? String, UUID(uuidString: generation) != nil
            else { return Self(enabled: false, generation: "invalid") }
            return Self(enabled: enabled, generation: generation)
        }
    }

    private var websiteIconPreference: WebsiteIconPreference

    public var showWebsiteIcons: Bool {
        get { websiteIconPreference.enabled }
        set {
            guard newValue != showWebsiteIcons else { return }
            let generation = UUID().uuidString
            let value: [String: Any] = ["enabled": newValue, "generation": generation]
            userDefaults?.set(value, forKey: DefaultsKey.showWebsiteIcons)
            websiteIconPreference = WebsiteIconPreference(enabled: newValue, generation: generation)
            websiteIcons.invalidate(removeFiles: true)
            crossProcessNotifier?.post(.websiteIconsChanged, origin: signalOrigin)
        }
    }

    public struct WebsiteIconTarget: Hashable, Sendable {
        public let version: ItemVersion
        fileprivate let generation: String
    }

    public func websiteIconTarget(for item: FfiVaultItem) -> WebsiteIconTarget? {
        guard item.cipherType == .login, !item.isApiCredential, item.login?.uris.isEmpty == false,
              showWebsiteIcons, let version = itemVersion(matching: item)
        else { return nil }
        return WebsiteIconTarget(version: version, generation: websiteIconPreference.generation)
    }

    public func websiteIconReady(for target: WebsiteIconTarget) -> Bool {
        showWebsiteIcons && websiteIconPreference.generation == target.generation
            && itemVersion(for: target.version.itemId) == target.version
            && confirmedWitness != nil && !syncInProgress && mutationsInFlight == 0
    }

    public func websiteIcon(for version: ItemVersion?) async -> CGImage? {
        let preference = websiteIconPreference
        guard let version, itemVersion(for: version.itemId) == version,
              let item = publishedItem(for: version.itemId),
              preference.enabled, let engine, let account = sessionAccount,
              let profile, profile.email.lowercased() == account.email.lowercased(),
              let request = WebsiteIconRequest(
                item: item, account: account, userID: profile.id, generation: preference.generation
              )
        else { return nil }
        let userID = profile.id
        let keychain = keychainStore
        let verifyIdentity: @MainActor () async -> Bool = { [weak self] in
            guard let witness = self?.confirmedWitness else { return false }
            let verified = try? await BlockingWork.run {
                guard ItemReadWitness(engine: engine) == witness,
                      engine.matchesWebsiteIconAccount(
                        baseUrl: account.baseUrl, email: account.email, userId: userID, deviceId: account.deviceId
                      ),
                      try keychain.loadAccountMetadata() == account
                else { return false }
                return ItemReadWitness(engine: engine) == witness
            }
            return verified == true && self?.confirmedWitness == witness
        }
        return await websiteIcons.image(for: request, version: version, verifyIdentity: verifyIdentity) { [weak self] in
            guard let self else { return false }
            return self.itemVersion(for: version.itemId) == version
                && self.confirmedWitness != nil && !self.syncInProgress && self.mutationsInFlight == 0
                && self.engine === engine && self.profile?.id == userID
                && self.sessionAccount == account && self.activeEngineBaseUrl == account.baseUrl
                && self.websiteIconPreference == preference
                && (self.userDefaults == nil || WebsiteIconPreference.read(self.userDefaults) == preference)
        }
    }

    public var sessionEpoch: UInt64 {
        sessionGeneration.current
    }

    public struct ItemVersion: Hashable, Sendable {
        public let itemId: String
        fileprivate let storeId: UUID
        fileprivate let session: UInt64
        fileprivate let generation: UInt64
    }

    public struct FolderMembership: Equatable, Sendable {
        fileprivate let storeId: UUID
        fileprivate let session: UInt64
        fileprivate let engineEpoch: UInt64
        fileprivate let folderId: Data
        fileprivate let witness: ItemReadWitness?
        fileprivate let stored: [Data]
        fileprivate let published: Set<ItemVersion>

        public var count: Int { stored.count }
    }

    private enum FolderMutation: Sendable {
        case create
        case existing(FfiVaultFolder)
    }

    public struct EnvironmentMembership: Equatable, Sendable {
        fileprivate let origin: ItemVersion
    }

    public struct ItemWrite: Sendable {
        public let item: FfiVaultItem
        public let version: ItemVersion?
    }

    private enum ItemPublication {
        case optimistic
        case refresh
        case unchangedCheck
        case readOnly
        case localWrite(itemId: String?)

        static func returnedItem(expected: String?, actual: String, written: Bool = true) -> Self {
            guard !actual.isEmpty else { return .refresh }
            if let expected, !expected.utf8.elementsEqual(actual.utf8) { return .refresh }
            return written ? .localWrite(itemId: actual) : .readOnly
        }

        func verified(previous: ItemReadWitness?, current: ItemReadWitness?) -> Self {
            guard let previous, let current else { return .refresh }
            switch self {
            case .unchangedCheck, .localWrite:
                return current.hasOneLocalChange(since: previous) ? self : .refresh
            case .readOnly:
                return previous == current ? self : .refresh
            case .optimistic, .refresh:
                return .refresh
            }
        }
    }

    private func itemIdentity(for id: String) -> PublishedItemIdentity? {
        guard let index = itemIdentities.index(forKey: id) else { return nil }
        let entry = itemIdentities[index]
        guard entry.key.utf8.elementsEqual(id.utf8) else { return nil }
        return entry.value
    }

    public func itemGeneration(for id: String) -> UInt64? {
        itemVersion(for: id)?.generation
    }

    public func itemVersion(for id: String) -> ItemVersion? {
        version(for: id, generation: itemIdentity(for: id)?.generation)
    }

    public func repromptVersion(for id: String) -> ItemVersion? {
        version(for: id, generation: itemIdentity(for: id)?.approval)
    }

    public func environmentMembership(for id: String, folderId: String? = nil) -> EnvironmentMembership? {
        guard let membership = itemIdentity(for: id)?.environment else { return nil }
        var generation = membership.generation
        if let folderId {
            guard let folder = publishedItem(for: id)?.folderId, folder.utf8.elementsEqual(folderId.utf8) else {
                return nil
            }
            generation = membership.folderGeneration
        }
        guard let origin = version(for: id, generation: generation) else { return nil }
        return EnvironmentMembership(origin: origin)
    }

    public func publishedNoteSubtitle(for id: String) -> String? {
        guard let item = publishedItem(for: id), item.cipherType == .secureNote,
              let identity = itemIdentity(for: id) else { return nil }
        return VaultItemSubtitle.text(for: item, summary: identity.noteSummary)
    }

    public func isCurrentSession(of version: ItemVersion) -> Bool {
        status == .unlocked && replacingSession != sessionEpoch
            && version.storeId == storeId && version.session == sessionEpoch
    }

    private func version(for id: String, generation: UInt64?) -> ItemVersion? {
        guard status == .unlocked, replacingSession != sessionEpoch, let generation else { return nil }
        return ItemVersion(itemId: id, storeId: storeId, session: sessionEpoch, generation: generation)
    }

    public func publishedItem(for id: String) -> FfiVaultItem? {
        guard status == .unlocked, replacingSession != sessionEpoch,
              let entry = itemIdentity(for: id)
        else { return nil }
        let source = entry.inTrash ? deletedItems : items
        guard source.indices.contains(entry.index),
              source[entry.index].id.utf8.elementsEqual(id.utf8)
        else { return nil }
        return source[entry.index]
    }

    public func itemVersion(matching item: FfiVaultItem) -> ItemVersion? {
        guard let version = itemVersion(for: item.id),
              let current = publishedItem(for: item.id),
              classifyItemChange(previous: item, current: current, authoritative: false) == .unchanged
        else { return nil }
        return version
    }

    public func confirmedTrashGeneration(for item: FfiVaultItem) -> UInt64? {
        guard item.deletedDate != nil, let version = itemVersion(matching: item) else { return nil }
        return confirmedTrashGeneration(for: version)
    }

    public func confirmedTrashGeneration(for version: ItemVersion) -> UInt64? {
        let id = version.itemId
        guard itemVersion(for: id) == version, let identity = itemIdentity(for: id), identity.inTrash,
              deletedItems.indices.contains(identity.index), deletedItems[identity.index].deletedDate != nil,
              trashMoveTails[id]?.isPending != true else { return nil }
        return identity.generation
    }

    public var canUnlockWithBiometrics: Bool {
        status == .locked
            && isBiometricUnlockEnabled
            && hasBiometricKeyStored
            && biometricAuthenticator.isBiometricAvailable(
                allowDevicePasscodeFallback: allowDevicePasscodeFallback
            )
    }

    public var canVerifyWithBiometrics: Bool {
        status == .unlocked
            && isBiometricUnlockEnabled
            && hasBiometricKeyStored
            && biometricAuthenticator.isBiometricAvailable(allowDevicePasscodeFallback: false)
    }

    static let biometricKeyMismatchMessage = "The stored biometric key does not match the unlocked vault."

    public let environment: AppEnvironment
    public let keychainStore: KeychainStore
    public let biometricAuthenticator: any BiometricAuthenticator
    public let clipboardService: ClipboardService
    public let credentialIdentitySyncService: CredentialIdentitySyncService

    public let userDefaults: UserDefaults?
    private let crossProcessNotifier: (any CrossProcessNotifying)?
    private let engineFactory: EngineFactory
    private let clock: VaultStoreClock
    private var engine: (any FfiVaultEngineProtocol)?
    private var activeEngineBaseUrl: String?
    @ObservationIgnored var websiteIcons: WebsiteIconLoader
    private var sessionAccount: KeychainAccountMetadata? {
        didSet {
            if let oldValue, oldValue != sessionAccount { trashAwaitingSync.removeAll() }
            if let oldValue, let sessionAccount, oldValue != sessionAccount {
                websiteIcons.invalidate(removeFiles: true)
            }
        }
    }
    private var idleLockTask: Task<Void, Never>?
    @ObservationIgnored private var automaticSyncTimerTask: Task<Void, Never>?
    @ObservationIgnored private var automaticSyncRun: (epoch: UInt64, token: UInt64, task: Task<Void, Never>)?
    @ObservationIgnored private var automaticSyncRunCounter: UInt64 = 0
    @ObservationIgnored private var bootstrapsInFlight = 0
    @ObservationIgnored private var automaticRefreshAfterBootstrap: AutomaticRefreshTrigger?
    @ObservationIgnored private var refreshRun: (token: UInt64, done: Task<Void, Never>)?
    @ObservationIgnored private var refreshRunCounter: UInt64 = 0
    @ObservationIgnored private var completedSyncCount: UInt64 = 0
    @ObservationIgnored private var accountSession: UInt64 = 0
    private let sessionGeneration = SessionGeneration()
    private nonisolated static let itemReads = ItemReadClock()
    private let storeId = UUID()
    private var replacingSession: UInt64?
    private var itemIdentities: [String: PublishedItemIdentity] = [:]
    @ObservationIgnored private var lastItemGeneration: UInt64 = 0
    @ObservationIgnored private var confirmedItemsStamp: UInt64 = 0
    private var confirmedWitness: ItemReadWitness?
    private var trashAwaitingSync: [String: UUID] = [:]
    public private(set) var trashDeletion: TrashDeletion?
    public var isDeletingTrash: Bool { trashDeletion?.isFinished == false }
    private var mutationsInFlight = 0
    @ObservationIgnored private var mutationSequence: UInt64 = 0
    @ObservationIgnored private var confirmedSnapshotStamp: UInt64 = 0
    @ObservationIgnored private var confirmedItems: [FfiVaultItem] = []
    @ObservationIgnored private var confirmedDeletedItems: [FfiVaultItem] = []
    @ObservationIgnored private var pendingTrashMoves: [PendingTrashMove] = []
    @ObservationIgnored private var pendingTrashMoveCounter: UInt64 = 0
    @ObservationIgnored private var trashMoveTails: [String: TrashMoveTail] = [:]
    private var biometricKeyGeneration: UInt64 = 0
    private let biometricKeyExecutor = BiometricKeyExecutor()
    @ObservationIgnored private var crossProcessObservations: [any CrossProcessObservation] = []
    @ObservationIgnored private var crossProcessSignalTail: Task<Void, Never>?
    @ObservationIgnored private let signalOrigin = UInt64.random(in: 1...UInt64.max)
    @ObservationIgnored private var engineRelocks: UInt64 = 0
    @ObservationIgnored private var isApplyingSharedPolicy = false
    @ObservationIgnored public private(set) var lockArrivals: UInt64 = 0
    @ObservationIgnored private var locksInFlight = 0
    @ObservationIgnored private var keyGivenSinceLockSignal = false
    @ObservationIgnored public var onPromptedUnlock: (@MainActor () -> Void)?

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
        credentialIdentitySyncService: CredentialIdentitySyncService = CredentialIdentitySyncService(),
        crossProcessNotifier: (any CrossProcessNotifying)? = nil,
        clock: VaultStoreClock = .live
    ) {
        self.clock = clock
        self.crossProcessNotifier = crossProcessNotifier
        self.environment = environment
        self.keychainStore = keychainStore
        self.biometricAuthenticator = biometricAuthenticator
        self.userDefaults = userDefaults
        self.websiteIcons = WebsiteIconLoader(directory: WebsiteIconLoader.directory(for: environment), now: clock.now)
        userDefaults?.removeObject(forKey: DefaultsKey.legacyItemUseCounts)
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
        self.allowDevicePasscodeFallback = storedPasscodeFallback ?? false
        self.idleAutoLockTimeoutSeconds = storedIdleTimeout ?? Self.defaultIdleAutoLockTimeoutSeconds
        self.clipboardClearTimeoutSeconds = resolvedClipboardTimeout
        self.autoCopyTotp = storedAutoCopyTotp ?? true
        self.websiteIconPreference = WebsiteIconPreference.read(userDefaults)
        if !showWebsiteIcons {
            websiteIcons.invalidate(removeFiles: true)
        }

        if let data = userDefaults?.data(forKey: DefaultsKey.frecencyMap),
           let decoded = try? JSONDecoder().decode([String: StoredFrecencyEntry].self, from: data) {
            self.frecency = decoded.mapValues {
                FfiFrecencyEntry(useCount: $0.useCount, lastUsedUnixSecs: $0.lastUsedUnixSecs)
            }
        }

        if let crossProcessNotifier {
            crossProcessObservations = [
                crossProcessNotifier.observe(.lock) { [weak self] origin in
                    MainActor.assumeIsolated { self?.enqueueCrossProcessSignal(.lock, origin: origin) }
                },
                crossProcessNotifier.observe(.policyChanged) { [weak self] origin in
                    MainActor.assumeIsolated { self?.enqueueCrossProcessSignal(.policyChanged, origin: origin) }
                },
                crossProcessNotifier.observe(.websiteIconsChanged) { [weak self] origin in
                    MainActor.assumeIsolated { self?.applyWebsiteIconPreference(origin: origin) }
                },
            ]
        }
    }

    public static func live(
        deviceName: String = AppEnvironment.defaultDeviceName,
        storageFallback: StorageFallbackPolicy = .bundleDefault,
        makeCrossProcessNotifier: (String) -> any CrossProcessNotifying = { DarwinCrossProcessNotifier(namespace: $0) }
    ) throws -> VaultStore {
        let environment = try AppEnvironment.live(
            deviceName: deviceName,
            storageFallback: storageFallback
        )
        let keychain = KeychainStore(environment: environment)
        let defaults = try environment.sharedUserDefaults(storageFallback: storageFallback)
        return VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: LocalAuthenticationBiometricAuthenticator(),
            clipboardService: ClipboardService(),
            userDefaults: defaults,
            crossProcessNotifier: makeCrossProcessNotifier(CrossProcessSignal.namespace(for: storageFallback))
        )
    }

    public static func liveOrUnavailable(
        deviceName: String = AppEnvironment.defaultDeviceName,
        storageFallback: StorageFallbackPolicy = .bundleDefault,
        makeCrossProcessNotifier: (String) -> any CrossProcessNotifying = { DarwinCrossProcessNotifier(namespace: $0) }
    ) -> LiveVaultStore {
        do {
            let store = try live(
                deviceName: deviceName,
                storageFallback: storageFallback,
                makeCrossProcessNotifier: makeCrossProcessNotifier
            )
            return LiveVaultStore(store: store, configurationFailure: nil)
        } catch {
            let scratch = FileManager.default.temporaryDirectory
                .appendingPathComponent("realcoffee-unavailable-\(UUID().uuidString)", isDirectory: true)
            let environment = AppEnvironment(
                keychainService: "io.damao.realcoffee.unavailable",
                storagePaths: StoragePaths(baseDirectory: scratch, source: .custom),
                deviceName: deviceName
            )
            let store = VaultStore(
                environment: environment,
                keychainStore: KeychainStore(environment: environment)
            )
            return LiveVaultStore(store: store, configurationFailure: error.localizedDescription)
        }
    }

    public func bootstrap() async throws {
        bootstrapsInFlight += 1
        defer { finishBootstrap() }
        websiteIcons.invalidate(removeFiles: false)
        advanceSession()
        let epoch = sessionEpoch
        replacingSession = epoch
        defer { finishSessionReplacement(epoch) }
        let keychain = keychainStore
        let factory = engineFactory
        let dbPath = environment.storagePaths.databaseURL.path
        let deviceName = environment.deviceName
        let preloadedEngine = engine

        let result = try await runBlocking { () -> (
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
        sessionAccount = result.metadata
        baseUrl = result.metadata?.baseUrl
        email = result.metadata?.email
        hasBiometricKeyStored = result.hasUserKey
        status = result.status
        if status == .signedOut {
            websiteIcons.invalidate(removeFiles: true)
        }

        if let snapshot = result.snapshot {
            applyUnlockedSnapshot(snapshot)
            await syncCredentialIdentitiesIfUnlocked()
            scheduleIdleAutoLockTimer()
            armAutomaticSyncTimer()
        } else {
            clearDecryptedCollections()
            profile = result.profile
            lastSyncAt = result.lastSyncAt
            cancelIdleAutoLockTimer()
            cancelAutomaticSyncTimer()
        }
        await reconcileBiometricKeyWithStalePolicySignature()
        if epoch == sessionEpoch {
            startAutomaticRefresh(.activation)
        }
    }

    private func reconcileBiometricKeyWithStalePolicySignature() async {
        guard status != .signedOut,
              hasBiometricKeyStored,
              userDefaults?.string(forKey: DefaultsKey.biometricKeyPolicySignature)
                != Self.policySignature(enabled: true, fallback: effectivePasscodeFallback)
        else {
            return
        }
        advanceBiometricKeyGeneration()
        let generation = biometricKeyGeneration
        let unlockedEngine = status == .unlocked ? engine : nil
        if unlockedEngine == nil {
            hasBiometricKeyStored = false
        }
        let task = enqueueBiometricKeyPolicyReconcile(engine: unlockedEngine)
        let stored = (try? await task.value) ?? false
        completeBiometricKeyOperation(generation: generation, stored: stored)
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

        websiteIcons.invalidate(removeFiles: false)
        advanceSession()
        let epoch = sessionEpoch
        replacingSession = epoch
        defer { finishSessionReplacement(epoch) }

        let result = try await runBlocking { () -> (
            engine: any FfiVaultEngineProtocol,
            outcome: FfiSignInOutcome,
            deviceId: String,
            tokens: FfiSessionTokens?,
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
                return (activeEngine, outcome, deviceId, nil, nil)
            case .unlocked:
                let tokens = try activeEngine.exportSessionForKeystore()
                let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
                return (activeEngine, outcome, deviceId, tokens, snapshot)
            }
        }

        guard epoch == sessionEpoch else {
            return result.outcome
        }

        let metadata = KeychainAccountMetadata(
            baseUrl: trimmedBaseUrl,
            email: normalizedEmail,
            deviceId: result.deviceId
        )
        if case .unlocked = result.outcome {
            let tokens = result.tokens
            let lock = userKeyLock
            try await biometricKeyExecutor.enqueue {
                try lock.withLock {
                    try keychain.saveAccountMetadata(metadata)
                    if let tokens {
                        try keychain.saveSessionTokens(tokens)
                    }
                }
            }.value
            guard epoch == sessionEpoch else {
                return result.outcome
            }
            await reconcileBiometricKeyAfterUnlock(engine: result.engine)
            guard epoch == sessionEpoch else {
                return result.outcome
            }
        }

        engine = result.engine
        activeEngineBaseUrl = trimmedBaseUrl
        if case .unlocked = result.outcome {
            sessionAccount = metadata
            self.baseUrl = trimmedBaseUrl
            self.email = normalizedEmail
            self.status = .unlocked
            if let snapshot = result.snapshot {
                applyUnlockedSnapshot(snapshot)
            }
            await syncCredentialIdentitiesIfUnlocked()
            scheduleIdleAutoLockTimer()
            armAutomaticSyncTimer()
            if syncAfterSignIn {
                _ = try await sync()
            }
        }
        return result.outcome
    }

    private func finishSessionReplacement(_ epoch: UInt64) {
        if replacingSession == epoch {
            replacingSession = nil
        }
    }

    private func relockUnlessUnlocked(_ attemptEngine: (any FfiVaultEngineProtocol)?) {
        guard let attemptEngine,
              !(status == .unlocked && engine === attemptEngine),
              attemptEngine.status() != .locked
        else {
            return
        }
        engineRelocks &+= 1
        try? attemptEngine.lock()
    }

    public func unlockWithPassword(_ masterPassword: String) async throws {
        let relocks = engineRelocks
        var attemptEngine: (any FfiVaultEngineProtocol)?
        defer { relockUnlessUnlocked(attemptEngine) }
        let epoch = sessionEpoch
        let syncsBeforeSnapshot = completedSyncCount
        let activeEngine = try await resolveEngineForSession()
        attemptEngine = activeEngine
        guard epoch == sessionEpoch else {
            return
        }
        let keychain = keychainStore

        let snapshot = try await runBlocking { () -> UnlockedSnapshot in
            try activeEngine.unlockWithPassword(masterPassword: masterPassword)
            try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            return try Self.loadUnlockedSnapshot(from: activeEngine)
        }

        guard epoch == sessionEpoch, relocks == engineRelocks else {
            return
        }

        await reconcileBiometricKeyAfterUnlock(engine: activeEngine)
        guard epoch == sessionEpoch, relocks == engineRelocks else {
            return
        }

        status = .unlocked
        applyUnlockedSnapshot(snapshot)
        if completedSyncCount != syncsBeforeSnapshot {
            await reloadUnlockedSnapshot(epoch: epoch)
        }
        await syncCredentialIdentitiesIfUnlocked()
        scheduleIdleAutoLockTimer()
        armAutomaticSyncTimer()
        startAutomaticRefresh(.unlock)
        if epoch == sessionEpoch, status == .unlocked {
            onPromptedUnlock?()
        }
    }

    public func verifyMasterPassword(_ masterPassword: String) async throws {
        let activeEngine = try requireUnlockedEngine()
        let epoch = sessionEpoch
        try await runBlocking {
            try activeEngine.verifyMasterPassword(masterPassword: masterPassword)
        }
        guard epoch == sessionEpoch, status == .unlocked else {
            throw FfiError.VaultLocked
        }
    }

    public func verifyWithBiometrics(reason: String) async throws {
        let activeEngine = try requireUnlockedEngine()
        guard isBiometricUnlockEnabled else {
            throw VaultStoreError.biometricsDisabled
        }
        let epoch = sessionEpoch
        let keychain = keychainStore
        let matches = try await runBlocking { () -> Bool in
            guard let storedKey = try keychain.loadUserKeyWithBiometricsOnly(reason: reason) else {
                throw VaultStoreError.missingBiometricKey
            }
            let sessionKey = try activeEngine.exportUserKeyForKeystore()
            return Self.constantTimeEqual(storedKey, sessionKey)
        }
        guard epoch == sessionEpoch, status == .unlocked else {
            throw FfiError.VaultLocked
        }
        guard matches else {
            throw BiometricAuthError.failed(Self.biometricKeyMismatchMessage)
        }
    }

    private nonisolated static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else {
            return false
        }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    public func unlockWithBiometrics(
        reason: String = "Unlock Real Coffee",
        allowDevicePasscodeFallback: Bool? = nil
    ) async throws {
        let relocks = engineRelocks
        var attemptEngine: (any FfiVaultEngineProtocol)?
        defer { relockUnlessUnlocked(attemptEngine) }
        let epoch = sessionEpoch
        let syncsBeforeSnapshot = completedSyncCount
        let activeEngine = try await resolveEngineForSession()
        attemptEngine = activeEngine
        guard epoch == sessionEpoch else {
            return
        }
        guard status != .signedOut else {
            throw FfiError.SignedOut
        }
        guard isBiometricUnlockEnabled else {
            throw VaultStoreError.biometricsDisabled
        }

        let keychain = keychainStore
        let hasKey = try await runBlocking {
            try keychain.hasUserKey()
        }
        guard epoch == sessionEpoch else {
            return
        }
        guard hasKey else {
            hasBiometricKeyStored = false
            throw VaultStoreError.missingBiometricKey
        }

        let snapshot: UnlockedSnapshot
        do {
            snapshot = try await runBlocking { () -> UnlockedSnapshot in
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

        guard epoch == sessionEpoch, relocks == engineRelocks else {
            return
        }

        hasBiometricKeyStored = true
        status = .unlocked
        applyUnlockedSnapshot(snapshot)
        if completedSyncCount != syncsBeforeSnapshot {
            await reloadUnlockedSnapshot(epoch: epoch)
        }
        await syncCredentialIdentitiesIfUnlocked()
        scheduleIdleAutoLockTimer()
        armAutomaticSyncTimer()
        startAutomaticRefresh(.unlock)
        if epoch == sessionEpoch, status == .unlocked {
            onPromptedUnlock?()
        }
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
        allowDevicePasscodeFallback && (persistedFlag(DefaultsKey.allowDevicePasscodeFallback) ?? false)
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
                            defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
                            return false
                        }
                        let persistedFallback = defaults.bool(forKey: DefaultsKey.allowDevicePasscodeFallback) ?? false
                        let keyBytes = try engine.exportUserKeyForKeystore()
                        let usedFallback = passcodeFallback && persistedFallback
                        try keychain.saveUserKey(
                            keyBytes,
                            allowDevicePasscodeFallback: usedFallback
                        )
                        defaults.set(
                            Self.policySignature(enabled: true, fallback: usedFallback),
                            forKey: DefaultsKey.biometricKeyPolicySignature
                        )
                        return true
                    } catch {
                        try? keychain.deleteUserKey()
                        defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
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
        let defaults = ThreadSafeUserDefaultsBox(userDefaults)
        _ = biometricKeyExecutor.enqueue {
            try lock.withLock {
                try keychain.deleteUserKey()
                defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
            }
        }
    }

    private nonisolated static func policySignature(enabled: Bool, fallback: Bool) -> String {
        "\(enabled ? 1 : 0):\(fallback ? 1 : 0)"
    }

    private func enqueueBiometricKeyPolicyReconcile(
        engine activeEngine: (any FfiVaultEngineProtocol)?
    ) -> Task<Bool, Error> {
        let keychain = keychainStore
        let lock = userKeyLock
        let defaults = ThreadSafeUserDefaultsBox(userDefaults)
        let memoryEnabled = isBiometricUnlockEnabled
        let memoryFallback = allowDevicePasscodeFallback
        return biometricKeyExecutor.enqueue { () -> Bool in
            let outcome = try? lock.withLock { () -> Bool in
                let enabled = memoryEnabled && (defaults.bool(forKey: DefaultsKey.biometricUnlockEnabled) ?? true)
                guard enabled else {
                    try? keychain.deleteUserKey()
                    defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
                    return false
                }
                let fallback = memoryFallback && (defaults.bool(forKey: DefaultsKey.allowDevicePasscodeFallback) ?? false)
                let signature = Self.policySignature(enabled: true, fallback: fallback)
                let stored = (try? keychain.hasUserKey()) ?? false
                if stored, defaults.string(forKey: DefaultsKey.biometricKeyPolicySignature) == signature {
                    return true
                }
                guard let activeEngine else {
                    try? keychain.deleteUserKey()
                    defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
                    return false
                }
                do {
                    let keyBytes = try activeEngine.exportUserKeyForKeystore()
                    try keychain.saveUserKey(keyBytes, allowDevicePasscodeFallback: fallback)
                    defaults.set(signature, forKey: DefaultsKey.biometricKeyPolicySignature)
                    return true
                } catch {
                    try? keychain.deleteUserKey()
                    defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
                    return (try? keychain.hasUserKey()) ?? false
                }
            }
            return outcome ?? ((try? keychain.hasUserKey()) ?? false)
        }
    }

    private func reconcileBiometricKeyWithPolicy() {
        let unlockedEngine = status == .unlocked ? engine : nil
        if unlockedEngine == nil {
            hasBiometricKeyStored = false
        }
        trackBiometricKeyCompletion(enqueueBiometricKeyPolicyReconcile(engine: unlockedEngine))
    }

    private func applyWebsiteIconPreference(origin: UInt64?) {
        guard origin != signalOrigin else { return }
        let preference = WebsiteIconPreference.read(userDefaults)
        guard websiteIconPreference != preference else { return }
        websiteIconPreference = preference
        websiteIcons.invalidate(removeFiles: true)
    }

    private func enqueueCrossProcessSignal(_ signal: CrossProcessSignal, origin: UInt64?) {
        if signal == .lock, origin != signalOrigin {
            noteLockTrigger()
        }
        let previous = crossProcessSignalTail
        crossProcessSignalTail = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else {
                return
            }
            switch signal {
            case .lock:
                await self.handleLockSignal(origin: origin)
            case .policyChanged:
                await self.handlePolicySignal()
            case .websiteIconsChanged, .keyOffered:
                return
            }
        }
    }

    func settleCrossProcessSignals() async {
        while let current = crossProcessSignalTail {
            await current.value
            if crossProcessSignalTail == current {
                return
            }
        }
    }

    private func broadcastLock() {
        guard let crossProcessNotifier else {
            return
        }
        crossProcessNotifier.post(.lock, origin: signalOrigin)
    }

    private func handleLockSignal(origin: UInt64?) async {
        if origin == signalOrigin {
            return
        }
        let keychain = keychainStore
        let persisted: KeychainAccountMetadata?
        let persistedReadFailed: Bool
        do {
            persisted = try await runBlocking { try keychain.loadAccountMetadata() }
            persistedReadFailed = false
        } catch {
            persisted = nil
            persistedReadFailed = true
        }

        let hadAccount = status != .signedOut || engine != nil
        if hadAccount, !persistedReadFailed, accountNoLongerMatches(persisted) {
            await applySharedSignOut()
        } else if status == .unlocked {
            try? await performLock(broadcast: false)
        } else {
            invalidateSessionAfterSharedLock()
        }
        if keyGivenSinceLockSignal {
            keyGivenSinceLockSignal = false
            broadcastLock()
        }
    }

    private func invalidateSessionAfterSharedLock() {
        advanceSession()
        advanceBiometricKeyGeneration()
        cancelIdleAutoLockTimer()
        cancelAutomaticSyncTimer()
    }

    private func accountNoLongerMatches(_ persisted: KeychainAccountMetadata?) -> Bool {
        guard let persisted else {
            return true
        }
        if let baseUrl, baseUrl != persisted.baseUrl {
            return true
        }
        if let email, email != persisted.email {
            return true
        }
        return false
    }

    private func handlePolicySignal() async {
        let enabled = persistedFlag(DefaultsKey.biometricUnlockEnabled) ?? true
        let fallback = persistedFlag(DefaultsKey.allowDevicePasscodeFallback) ?? false
        isApplyingSharedPolicy = true
        isBiometricUnlockEnabled = enabled
        allowDevicePasscodeFallback = fallback
        isApplyingSharedPolicy = false

        advanceBiometricKeyGeneration()
        let generation = biometricKeyGeneration
        let unlockedEngine = status == .unlocked ? engine : nil
        let task = enqueueBiometricKeyPolicyReconcile(engine: unlockedEngine)
        let stored = (try? await task.value) ?? false
        completeBiometricKeyOperation(generation: generation, stored: stored)
    }

    func settleBiometricKeyOperations() async {
        await biometricKeyExecutor.settle()
    }

    public func lock() async throws {
        try await performLock(broadcast: true)
    }

    private func advanceSession() {
        if isDeletingTrash { mutationsInFlight -= 1 }
        trashDeletion?.stop()
        trashDeletion = nil
        sessionGeneration.advance()
    }

    public func noteLockTrigger() {
        trashDeletion?.stop()
        lockArrivals &+= 1
        websiteIcons.invalidate(removeFiles: false)
    }

    private func performLock(broadcast: Bool) async throws {
        noteLockTrigger()
        locksInFlight += 1
        defer { locksInFlight -= 1 }
        cancelIdleAutoLockTimer()
        cancelAutomaticSyncTimer()
        advanceSession()
        advanceBiometricKeyGeneration()
        trackBiometricKeyCompletion(enqueueBiometricKeyRefresh())
        clearDecryptedCollections()

        guard let activeEngine = engine, status != .signedOut else {
            status = .signedOut
            return
        }

        status = .locked
        if broadcast {
            broadcastLock()
        }
        try await runBlocking {
            try activeEngine.lock()
        }
    }

    private func resetInMemorySession() {
        websiteIcons.invalidate(removeFiles: true)
        engine = nil
        activeEngineBaseUrl = nil
        sessionAccount = nil
        status = .signedOut
        clearDecryptedCollections()
        profile = nil
        lastSyncAt = nil
        accountSession &+= 1
        syncInProgress = false
        refreshRun = nil
        frecency = [:]
        baseUrl = nil
        email = nil
        hasBiometricKeyStored = false
        userDefaults?.removeObject(forKey: DefaultsKey.frecencyMap)
        PasskeyRegistrationLedger(defaults: userDefaults).removeAll()
    }

    private func applySharedSignOut() async {
        noteLockTrigger()
        cancelIdleAutoLockTimer()
        cancelAutomaticSyncTimer()
        advanceSession()
        advanceBiometricKeyGeneration()
        let activeEngine = engine
        resetInMemorySession()
        if let activeEngine {
            try? await runBlocking { try activeEngine.lock() }
        }
    }

    public func signOut() async throws {
        noteLockTrigger()
        cancelIdleAutoLockTimer()
        cancelAutomaticSyncTimer()
        advanceSession()
        advanceBiometricKeyGeneration()

        let activeEngine = engine
        resetInMemorySession()

        let keychain = keychainStore
        let lock = userKeyLock
        let defaults = ThreadSafeUserDefaultsBox(userDefaults)
        let legacyDirectories = environment.legacyStorageDirectories
        do {
            try await biometricKeyExecutor.enqueue {
                if let activeEngine {
                    try activeEngine.signOut()
                }
                try lock.withLock {
                    try keychain.clearAll()
                    defaults.remove(forKey: DefaultsKey.biometricKeyPolicySignature)
                }
                StorageMigration().removeLegacyStores(in: legacyDirectories)
            }.value
        } catch {
            broadcastLock()
            throw error
        }
        broadcastLock()
        await clearCredentialIdentities()
    }

    @discardableResult
    public func sync() async throws -> FfiSyncSummary {
        let session = accountSession
        while let run = refreshRun {
            await run.done.value
        }
        guard session == accountSession else {
            throw FfiError.SignedOut
        }
        return try await performSync(recordsUserActivity: true)
    }

    @discardableResult
    public func refreshIfChanged() async throws -> Bool {
        guard !syncInProgress, !isDeletingTrash else {
            throw VaultStoreError.syncAlreadyInProgress
        }
        refreshRunCounter &+= 1
        let token = refreshRunCounter
        let (finished, finish) = AsyncStream<Void>.makeStream()
        refreshRun = (token, Task { for await _ in finished {} })
        defer {
            finish.finish()
            if refreshRun?.token == token {
                refreshRun = nil
            }
        }
        return try await performSync(
            recordsUserActivity: false,
            adoptsStoredSession: true,
            unchanged: { !$0 }
        ) { engine in
            if case .synced = try engine.syncIfChanged() {
                return true
            }
            return false
        }
    }

    private func performSync(recordsUserActivity: Bool) async throws -> FfiSyncSummary {
        try await performSync(
            recordsUserActivity: recordsUserActivity,
            adoptsStoredSession: false,
            unchanged: { _ in false }
        ) { try $0.sync() }
    }

    private func performSync<Outcome: Sendable>(
        recordsUserActivity: Bool,
        adoptsStoredSession: Bool,
        unchanged: (Outcome) -> Bool,
        _ operation: @escaping @Sendable (any FfiVaultEngineProtocol) throws -> Outcome
    ) async throws -> Outcome {
        guard !syncInProgress, !isDeletingTrash else {
            throw VaultStoreError.syncAlreadyInProgress
        }
        let epoch = sessionEpoch
        let session = accountSession
        let previousWitness = confirmedWitness
        let awaitingDates = trashAwaitingSync
        let stamp = confirmedItemsStamp
        let mutation = mutationSequence
        let startedAlone = mutationsInFlight == 0
        syncInProgress = true
        confirmedWitness = nil
        let activeEngine: any FfiVaultEngineProtocol
        do {
            activeEngine = try await resolveEngineForSession()
            guard session == accountSession, status != .signedOut else {
                throw FfiError.SignedOut
            }
        } catch {
            if session == accountSession {
                syncInProgress = false
            }
            throw error
        }

        defer {
            if session == accountSession {
                syncInProgress = false
                completedSyncCount &+= 1
            }
        }

        let generation = sessionGeneration
        let account = sessionAccount
        let keychain = keychainStore
        let lock = userKeyLock
        let result = try await runSessionBound { () -> (
            summary: Outcome,
            profile: FfiVaultProfile?,
            lastSyncAt: Date?,
            snapshot: UnlockedSnapshot?
        ) in
            try generation.require(epoch)
            if adoptsStoredSession {
                try Self.adoptStoredSession(on: activeEngine, for: account, keychain: keychain, lock: lock)
            }
            try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            let summary = try Self.savingRefreshedSession(from: activeEngine, for: account, keychain: keychain, lock: lock) {
                try operation(activeEngine)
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
            if session == accountSession, status == .unlocked {
                await reloadUnlockedSnapshot(epoch: sessionEpoch)
                await syncCredentialIdentitiesIfUnlocked()
            }
            return result.summary
        }

        profile = result.profile
        lastSyncAt = result.lastSyncAt
        if let snapshot = result.snapshot, status == .unlocked {
            let checkedOnly = unchanged(result.summary)
            let isolatedCheck = checkedOnly && startedAlone
                && mutation == mutationSequence && stamp == confirmedItemsStamp
            let source: ItemPublication = isolatedCheck ? .unchangedCheck : .refresh
            let verified = source.verified(previous: previousWitness, current: snapshot.witness)
            let published = applyUnlockedSnapshot(snapshot, source: verified)
            if published, !checkedOnly { confirmTrashDates(awaitingDates) }
            await syncCredentialIdentitiesIfUnlocked()
            if recordsUserActivity {
                recordUserActivity()
            }
            await settleAbandonedPasskeyRegistrations(recordsUserActivity: recordsUserActivity)
        }
        return result.summary
    }

    @discardableResult
    public func createItem(_ item: NewFfiVaultItem) async throws -> FfiVaultItem {
        try await createItemWithVersion(item).item
    }

    public func createItemWithVersion(_ item: NewFfiVaultItem) async throws -> ItemWrite {
        try await writeItem(expectedId: nil) {
            try $0.engine.createItem(item: item, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    @discardableResult
    public func updateItem(_ item: FfiVaultItem) async throws -> FfiVaultItem {
        try await updateItemWithVersion(item).item
    }

    public func updateItemWithVersion(_ item: FfiVaultItem, verifyDestination: Bool = false) async throws -> ItemWrite {
        try await writeItem(expectedId: item.id) {
            if verifyDestination { try $0.requireDestination(item.folderId) }
            return try $0.engine.updateItem(item: item, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    public func updateEditedItem(
        _ item: FfiVaultItem,
        fieldSources: [UInt32?],
        uriSources: [UInt32?],
        verifyDestination: Bool = false
    ) async throws -> ItemWrite {
        try await writeItem(expectedId: item.id) {
            if verifyDestination { try $0.requireDestination(item.folderId) }
            return try $0.engine.updateEditedItem(
                item: item,
                fieldSources: fieldSources,
                uriSources: uriSources,
                expectedEpoch: $0.engineSessionEpoch
            )
        }
    }

    private func writeItem(
        expectedId: String?,
        _ operation: @escaping @Sendable (CapturedEngine) throws -> FfiVaultItem
    ) async throws -> ItemWrite {
        var published: ItemVersion?
        let saved = try await mutateVault(
            didPublish: { item in
                if let expectedId, !expectedId.utf8.elementsEqual(item.id.utf8) { return }
                published = self.itemVersion(matching: item)
            },
            publication: { .returnedItem(expected: expectedId, actual: $0.id) },
            operation
        )
        guard let published, itemVersion(for: saved.id) == published else {
            return ItemWrite(item: saved, version: nil)
        }
        return ItemWrite(item: saved, version: published)
    }

    public func softDeleteItem(id: String, awaitingSync: Bool = false) async throws {
        let epoch = sessionEpoch
        let deletedDate = clock.now().formatted(.iso8601)
        try await moveInTrash(
            id: id, kind: .moveToTrash(deletedDate: deletedDate), publication: { _ in .localWrite(itemId: id) }
        ) {
            try $0.engine.softDeleteItem(id: id, expectedEpoch: $0.engineSessionEpoch)
        }
        if awaitingSync, epoch == sessionEpoch { trashAwaitingSync[id] = UUID() }
    }

    @discardableResult
    public func restoreItem(id: String) async throws -> FfiVaultItem {
        try await moveInTrash(
            id: id, kind: .restore, publication: { .returnedItem(expected: id, actual: $0.id) }
        ) {
            try $0.engine.restoreItem(id: id, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    public func deleteItem(id: String) async throws {
        try await moveInTrash(id: id, kind: .purge, publication: { _ in .localWrite(itemId: id) }) {
            try $0.engine.deleteItem(id: id, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    public var canDeleteTrash: Bool {
        guard status == .unlocked, replacingSession != sessionEpoch, !isDeletingTrash, !syncInProgress,
              mutationsInFlight == 0, locksInFlight == 0, let account = sessionAccount,
              activeEngineBaseUrl == account.baseUrl, let engine else { return false }
        return engine.hasTrashSession()
    }

    public func trashTarget(for version: ItemVersion) -> TrashDeletion.Target? {
        let id = version.itemId
        guard trashAwaitingSync[id] == nil, confirmedTrashGeneration(for: version) != nil,
              let item = publishedItem(for: id),
              item.organizationId == nil, item.collectionIds.isEmpty,
              !id.isEmpty, id != ".", id != "..", !id.contains("/"), !id.contains("\\"),
              id.rangeOfCharacter(from: .controlCharacters) == nil,
              id == id.trimmingCharacters(in: .whitespacesAndNewlines),
              let revision = item.revisionDate, let deletion = item.deletedDate,
              Self.isTrashTimestamp(revision), Self.isTrashTimestamp(deletion) else { return nil }
        return TrashDeletion.Target(version: version, revisionDate: revision, deletedDate: deletion, lockMark: lockArrivals)
    }

    private static func isTrashTimestamp(_ value: String) -> Bool {
        let timestamp = /[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:Z|[+-][0-9]{2}:[0-9]{2})/
        guard value.wholeMatch(of: timestamp) != nil else { return false }
        let style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, includingFractionalSeconds: value.contains("."))
        return (try? style.parse(value)) != nil
    }

    public func hasCurrentTrashTarget(_ target: TrashDeletion.Target) -> Bool {
        guard target.lockMark == lockArrivals, trashAwaitingSync[target.version.itemId] == nil,
              confirmedTrashGeneration(for: target.version) != nil,
              let item = publishedItem(for: target.version.itemId) else { return false }
        return item.revisionDate?.utf8.elementsEqual(target.revisionDate.utf8) == true
            && item.deletedDate?.utf8.elementsEqual(target.deletedDate.utf8) == true
    }

    public func containsEntireTrash(_ targets: [TrashDeletion.Target]) -> Bool {
        guard canDeleteTrash, targets.count == deletedItems.count, let engine,
              let epoch = try? engine.sessionEpoch(),
              let ids = try? engine.trashedItemIds(expectedEpoch: epoch), ids.count == targets.count else {
            return false
        }
        let expected = Set(targets.map { Data($0.version.itemId.utf8) })
        return expected.count == targets.count && expected == Set(ids.map { Data($0.utf8) })
    }

    public func dismissTrashDeletion(_ deletion: TrashDeletion) {
        if trashDeletion === deletion, deletion.isFinished { trashDeletion = nil }
    }

    private func confirmTrashDates(_ awaiting: [String: UUID]) {
        for (id, token) in awaiting where trashAwaitingSync[id] == token {
            trashAwaitingSync.removeValue(forKey: id)
        }
    }

    private func trashAuthorization() -> TrashAuthorization? {
        guard status == .unlocked, let engine, let account = sessionAccount,
              activeEngineBaseUrl == account.baseUrl else { return nil }
        return TrashAuthorization(
            engine: engine, generation: sessionGeneration, account: account,
            keychain: keychainStore, lock: userKeyLock
        )
    }

    public func refreshTrash() async throws {
        guard !isDeletingTrash, let authorization = trashAuthorization() else { throw FfiError.SignedOut }
        try await refreshTrash(using: authorization)
    }

    private func refreshTrash(using authorization: TrashAuthorization) async throws {
        while let run = refreshRun { await run.done.value }
        guard authorization.epoch == sessionEpoch, status == .unlocked, engine === authorization.engine else {
            throw FfiError.SignedOut
        }
        guard !syncInProgress else { throw VaultStoreError.syncAlreadyInProgress }
        let session = accountSession
        let awaitingDates = trashAwaitingSync
        syncInProgress = true
        confirmedWitness = nil
        defer {
            if session == accountSession {
                syncInProgress = false
                completedSyncCount &+= 1
            }
        }
        let snapshot = try await runSessionBound {
            _ = try authorization.storageWitness()
            _ = try authorization.engine.syncTrash(expectedEpoch: authorization.engineEpoch)
            let witness = try authorization.storageWitness()
            let snapshot = try Self.loadUnlockedSnapshot(from: authorization.engine)
            guard snapshot.witness == witness, try authorization.storageWitness() == witness else {
                throw FfiError.SignedOut
            }
            return snapshot
        }
        guard authorization.epoch == sessionEpoch, status == .unlocked, engine === authorization.engine,
              let witness = snapshot.witness, ItemReadWitness(engine: authorization.engine) == witness,
              applyUnlockedSnapshot(snapshot) else { throw FfiError.SignedOut }
        confirmTrashDates(awaitingDates)
        let visible = withoutQuarantinedPasskeys(snapshot.items)
        try? await credentialIdentitySyncService.sync(frecency: frecency) {
            try await BlockingWork.run {
                guard try authorization.storageWitness() == witness else { throw FfiError.SignedOut }
                return visible
            }
        }
    }

    public func deleteTrashedItems(_ targets: [TrashDeletion.Target]) async -> TrashDeletion? {
        guard canDeleteTrash, !Task.isCancelled, !targets.isEmpty, let authorization = trashAuthorization(),
              Set(targets.map({ $0.version.itemId })).count == targets.count,
              targets.allSatisfy({ hasCurrentTrashTarget($0) }) else { return nil }

        let deletion = TrashDeletion(total: targets.count)
        trashDeletion = deletion
        confirmedWitness = nil
        mutationsInFlight += 1
        mutationSequence &+= 1
        defer {
            if trashDeletion === deletion { mutationsInFlight -= 1 }
        }
        recordUserActivity()

        var removed = [TrashDeletion.Target]()
        for target in targets {
            guard trashDeletion === deletion, !Task.isCancelled, !deletion.cancellation.isCancelled() else { break }
            guard hasCurrentTrashTarget(target) else {
                deletion.record(.skipped)
                continue
            }
            let outcome = await deleteTrashedItem(target, using: authorization, cancellation: deletion.cancellation)
            if outcome == .deleted { removed.append(target) }
            deletion.record(outcome)
        }

        guard trashDeletion === deletion, authorization.epoch == sessionEpoch, status == .unlocked else { return nil }
        deletion.beginRefresh()
        do {
            try await refreshTrash(using: authorization)
            deletion.finish(refreshed: true)
        } catch {
            guard trashDeletion === deletion, authorization.epoch == sessionEpoch, status == .unlocked else { return nil }
            let current = removed.filter { hasCurrentTrashTarget($0) }
            let ids = Set(current.map { Data($0.version.itemId.utf8) })
            if !ids.isEmpty {
                confirmedDeletedItems.removeAll { ids.contains(Data($0.id.utf8)) }
                publishItemCollections(source: .readOnly)
            }
            deletion.finish(refreshed: false)
        }
        return trashDeletion === deletion ? deletion : nil
    }

    private func deleteTrashedItem(
        _ target: TrashDeletion.Target, using authorization: TrashAuthorization, cancellation: FfiTrashCancellation
    ) async -> FfiTrashOutcome {
        do {
            return try await withTaskCancellationHandler {
                try await runSessionBound {
                    guard authorization.matchesSession() else { return FfiTrashOutcome.unauthorized }
                    guard !cancellation.isCancelled() else { return .stopped }
                    let outcome = try authorization.engine.deleteTrashedItem(
                        id: target.version.itemId, revisionDate: target.revisionDate,
                        deletedDate: target.deletedDate, expectedEpoch: authorization.engineEpoch,
                        cancellation: cancellation, authorization: authorization
                    )
                    if !authorization.matchesSession() { cancellation.cancel() }
                    return outcome
                }
            } onCancel: {
                cancellation.cancel()
            }
        } catch FfiError.SignedOut {
            return .unauthorized
        } catch {
            return .unknown
        }
    }

    private func moveInTrash<T: Sendable>(
        id: String,
        kind: PendingTrashMove.Kind,
        publication: (T) -> ItemPublication,
        _ operation: @escaping @Sendable (CapturedEngine) throws -> T
    ) async throws -> T {
        _ = try requireUnlockedEngine()
        pendingTrashMoveCounter &+= 1
        let token = pendingTrashMoveCounter
        let epoch = sessionEpoch
        let previous = trashMoveTails[id]?.done
        let (finished, finish) = AsyncStream<Void>.makeStream()
        let tail = TrashMoveTail(done: Task { for await _ in finished {} })
        trashMoveTails[id] = tail
        defer {
            finish.finish()
            if trashMoveTails[id] === tail {
                trashMoveTails[id] = nil
            }
            tail.isPending = false
        }
        pendingTrashMoves.append(PendingTrashMove(token: token, epoch: epoch, id: id, kind: kind))
        publishItemCollections(invalidating: id)
        do {
            await previous?.value
            guard epoch == sessionEpoch else {
                throw FfiError.VaultLocked
            }
            return try await mutateVault(
                settlingTrashMove: token,
                publication: publication,
                operation
            )
        } catch {
            pendingTrashMoves.removeAll { $0.token == token }
            if status == .unlocked {
                publishItemCollections()
            }
            throw error
        }
    }

    public var canChangeFolders: Bool {
        status == .unlocked && replacingSession != sessionEpoch
    }

    private func publishedMembers(ofFolder id: String) -> Set<ItemVersion>? {
        var published = Set<ItemVersion>()
        for collection in [items, deletedItems] {
            for item in collection where item.folderId == id {
                guard item.folderId?.utf8.elementsEqual(id.utf8) == true,
                      let version = itemVersion(for: item.id), published.insert(version).inserted else { return nil }
            }
        }
        return published
    }

    public func members(ofFolder id: String) -> FolderMembership? {
        guard canChangeFolders, let engine, let epoch = try? engine.sessionEpoch(),
              let published = publishedMembers(ofFolder: id) else { return nil }
        let witness = ItemReadWitness(engine: engine)
        guard let stored = try? engine.folderMemberVersions(folderId: id, expectedEpoch: epoch),
              published.count <= stored.count else { return nil }
        return FolderMembership(
            storeId: storeId, session: sessionEpoch, engineEpoch: epoch, folderId: Data(id.utf8),
            witness: witness, stored: stored, published: published
        )
    }

    public func hasCurrentMembers(_ members: FolderMembership, ofFolder id: String) -> Bool {
        guard canChangeFolders, let engine, members.storeId == storeId, members.session == sessionEpoch,
              members.folderId.elementsEqual(id.utf8), members.published == publishedMembers(ofFolder: id)
        else { return false }
        if let witness = members.witness, witness == ItemReadWitness(engine: engine) { return true }
        let current = try? engine.folderMemberVersions(folderId: id, expectedEpoch: members.engineEpoch)
        return current == members.stored
    }

    @discardableResult
    public func createFolder(name: String) async throws -> FfiVaultFolder {
        try await mutateVault(folderMutation: .create, publication: { _ in .localWrite(itemId: nil) }) {
            try $0.engine.createFolder(name: name, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    @discardableResult
    public func renameFolder(_ folder: FfiVaultFolder, name: String) async throws -> FfiVaultFolder {
        try await mutateVault(
            folderMutation: .existing(folder),
            publication: { renamed in
                guard renamed.id.utf8.elementsEqual(folder.id.utf8) else { return .refresh }
                return .localWrite(itemId: nil)
            }
        ) {
            try $0.engine.renameFolder(folder: folder, name: name, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    public func deleteFolder(_ folder: FfiVaultFolder, confirming membership: FolderMembership? = nil) async throws {
        if let membership, !hasCurrentMembers(membership, ofFolder: folder.id) {
            throw FfiError.Conflict(message: "folder items changed; sync again")
        }
        try await mutateVault(folderMutation: .existing(folder), publication: { _ in .refresh }) {
            if let membership {
                try $0.engine.deleteFolderIfUnchanged(
                    folder: folder, members: membership.stored, expectedEpoch: membership.engineEpoch
                )
            } else {
                try $0.engine.deleteFolder(folder: folder, expectedEpoch: $0.engineSessionEpoch)
            }
        }
    }

    public func listPasskeys(
        rpId: String,
        allowCredentialIds: [Data] = []
    ) async throws -> [FfiVaultPasskeyEntry] {
        let activeEngine = try requireUnlockedEngine()
        return try await runBlocking {
            try activeEngine.listPasskeysForRp(
                rpId: rpId,
                allowCredentialIds: allowCredentialIds
            )
        }
    }

    public func sshPrivateKey(forItemId id: String) async throws -> String? {
        let activeEngine = try requireUnlockedEngine()
        guard let version = itemVersion(for: id), publishedItem(for: id)?.cipherType == .sshKey else { return nil }
        guard !syncInProgress, mutationsInFlight == 0 else {
            throw FfiError.Conflict(message: "The vault is updating. Try again.")
        }
        let mutation = mutationSequence
        let syncCount = completedSyncCount
        let epoch = sessionEpoch
        let generation = sessionGeneration
        do {
            guard let witness = confirmedWitness else { throw ChangedPrivateKeySource() }
            let key = try await runSessionBound { () -> String? in
                try generation.require(epoch)
                guard ItemReadWitness(engine: activeEngine) == witness else { throw ChangedPrivateKeySource() }
                let result = Result { try activeEngine.sshPrivateKey(id: id, expectedEpoch: witness.engineEpoch) }
                guard ItemReadWitness(engine: activeEngine) == witness else { throw ChangedPrivateKeySource() }
                return try result.get()
            }
            guard epoch == sessionEpoch, status == .unlocked else {
                throw status == .signedOut ? FfiError.SignedOut : FfiError.VaultLocked
            }
            guard !Task.isCancelled, engine === activeEngine, itemVersion(for: id) == version else { return nil }
            guard !syncInProgress, completedSyncCount == syncCount,
                  mutationsInFlight == 0, mutationSequence == mutation
            else { throw FfiError.Conflict(message: "The vault changed during the request. Try again.") }
            guard confirmedWitness == witness, ItemReadWitness(engine: activeEngine) == witness else {
                throw ChangedPrivateKeySource()
            }
            recordUserActivity()
            return key
        } catch is ChangedPrivateKeySource {
            if engine === activeEngine, itemVersion(for: id) == version, !syncInProgress, mutationsInFlight == 0 {
                confirmedWitness = nil
                try reloadItemsFromSharedStorage()
            }
            return nil
        }
    }

    @discardableResult
    public func createPasskey(_ request: FfiCreatePasskeyRequest) async throws -> FfiCreatePasskeyOutcome {
        try await mutateVault(publication: { .returnedItem(expected: request.targetItemId, actual: $0.item.id) }) {
            try $0.engine.createPasskey(request: request, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    @discardableResult
    public func assertPasskey(_ request: FfiAssertPasskeyRequest) async throws -> FfiAssertPasskeyOutcome {
        try await mutateVault(publication: {
            .returnedItem(expected: request.itemId, actual: $0.item.id, written: $0.response.counterUpdated)
        }) {
            try $0.engine.assertPasskey(request: request, expectedEpoch: $0.engineSessionEpoch)
        }
    }

    public func beginPasskeyRegistration(
        userHandle: Data,
        attachesToExistingItem: Bool,
        now: Date = .now
    ) -> PasskeyRegistrationTicket {
        let creation = PasskeyRegistrationLedger.creationDate(for: now)
        let ticket = PasskeyRegistrationTicket(
            creationDate: creation.text,
            fingerprint: PasskeyRegistrationLedger.fingerprint(userHandle: userHandle, creationDate: creation.date),
            attachesToExistingItem: attachesToExistingItem
        )
        passkeyRegistrationLedger.insert(
            PasskeyRegistrationRecord(
                fingerprint: ticket.fingerprint,
                attachesToExistingItem: attachesToExistingItem,
                startedAtUnixSecs: Int64(now.timeIntervalSince1970),
                abandoned: false,
                credentialKey: nil
            )
        )
        return ticket
    }

    public func endPasskeyRegistration(_ ticket: PasskeyRegistrationTicket) {
        passkeyRegistrationLedger.remove(fingerprint: ticket.fingerprint)
    }

    public func abandonPasskeyRegistration(
        _ ticket: PasskeyRegistrationTicket,
        createdCredentialId: Data? = nil
    ) async -> PasskeyRegistrationCleanup {
        passkeyRegistrationLedger.markAbandoned(fingerprint: ticket.fingerprint, credentialIdRaw: createdCredentialId)
        let keys = passkeyRegistrationLedger.record(fingerprint: ticket.fingerprint)?.keys
            ?? [ticket.fingerprint]
        let outcome = await removeRegisteredPasskey(
            keys: keys,
            attachesToExistingItem: ticket.attachesToExistingItem,
            recordsUserActivity: true
        )
        if case .removed = outcome {
            passkeyRegistrationLedger.remove(fingerprint: ticket.fingerprint)
        }
        await syncCredentialIdentitiesIfUnlocked()
        return outcome
    }

    public func withoutQuarantinedPasskeys(_ items: [FfiVaultItem]) -> [FfiVaultItem] {
        PasskeyRegistrationLedger.withoutCredentials(matching: quarantinedPasskeyFingerprints, in: items)
    }

    private var passkeyRegistrationLedger: PasskeyRegistrationLedger {
        PasskeyRegistrationLedger(defaults: userDefaults)
    }

    private var quarantinedPasskeyFingerprints: Set<String> {
        passkeyRegistrationLedger.hiddenKeys
    }

    private func removeRegisteredPasskey(
        keys fingerprints: Set<String>,
        attachesToExistingItem: Bool,
        recordsUserActivity: Bool
    ) async -> PasskeyRegistrationCleanup {
        do {
            try reloadItemsFromSharedStorage()
            let owners = (confirmedItems + confirmedDeletedItems).filter { item in
                item.login?.fido2Credentials.contains { PasskeyRegistrationLedger.matches($0, in: fingerprints) } ?? false
            }
            guard !owners.isEmpty else {
                return .notFound
            }
            for owner in owners {
                if attachesToExistingItem {
                    var stripped = owner
                    stripped.login?.fido2Credentials.removeAll { PasskeyRegistrationLedger.matches($0, in: fingerprints) }
                    let updated = stripped
                    _ = try await mutateVault(
                        recordsUserActivity: recordsUserActivity,
                        publication: { (returned: FfiVaultItem) in
                            .returnedItem(expected: owner.id, actual: returned.id)
                        }
                    ) {
                        try $0.engine.updateItem(item: updated, expectedEpoch: $0.engineSessionEpoch)
                    }
                } else {
                    let id = owner.id
                    try await mutateVault(
                        recordsUserActivity: recordsUserActivity,
                        publication: { _ in .localWrite(itemId: id) }
                    ) {
                        try $0.engine.deleteItem(id: id, expectedEpoch: $0.engineSessionEpoch)
                    }
                }
            }
            return .removed
        } catch {
            return .failed(error)
        }
    }

    private func settleAbandonedPasskeyRegistrations(recordsUserActivity: Bool) async {
        for record in passkeyRegistrationLedger.settleable(now: .now) {
            let outcome = await removeRegisteredPasskey(
                keys: record.keys,
                attachesToExistingItem: record.attachesToExistingItem,
                recordsUserActivity: recordsUserActivity
            )
            switch outcome {
            case .removed, .notFound:
                passkeyRegistrationLedger.remove(fingerprint: record.fingerprint)
            case .failed:
                continue
            }
        }
    }

    private func mutateVault<T: Sendable>(
        recordsUserActivity: Bool = true,
        settlingTrashMove trashMoveToken: UInt64? = nil,
        folderMutation: FolderMutation? = nil,
        didPublish: (T) -> Void = { _ in },
        publication: (T) -> ItemPublication,
        _ operation: @escaping @Sendable (CapturedEngine) throws -> T
    ) async throws -> T {
        let activeEngine = try requireUnlockedEngine()
        let captured = CapturedEngine(engine: activeEngine, engineSessionEpoch: try activeEngine.sessionEpoch())
        let startedAlone = mutationsInFlight == 0 && !syncInProgress
        mutationsInFlight += 1
        defer { mutationsInFlight -= 1 }
        mutationSequence &+= 1
        let mutation = mutationSequence
        let syncCount = completedSyncCount
        let stamp = confirmedItemsStamp
        let previousWitness = confirmedWitness
        confirmedWitness = nil
        let epoch = sessionEpoch
        let generation = sessionGeneration
        let account = sessionAccount
        let keychain = keychainStore
        let lock = userKeyLock

        if folderMutation != nil {
            guard replacingSession != epoch else {
                throw FfiError.VaultLocked
            }
            guard let account, activeEngineBaseUrl == account.baseUrl else {
                throw FfiError.SignedOut
            }
        }
        if case .existing(let folder) = folderMutation {
            guard !folder.id.isEmpty,
                  let current = folders.first(where: { $0.id.utf8.elementsEqual(folder.id.utf8) }),
                  current == folder, current.name.utf8.elementsEqual(folder.name.utf8) else {
                throw FfiError.Conflict(message: "folder changed; sync again")
            }
        }
        let result = try await runSessionBound { () -> (value: T, snapshot: UnlockedSnapshot) in
            if folderMutation != nil {
                try lock.withLock {
                    guard let account, try keychain.loadAccountMetadata() == account else {
                        throw FfiError.SignedOut
                    }
                    try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
                }
            } else {
                try Self.ensureSessionAttached(on: activeEngine, keychain: keychain)
            }
            try generation.require(epoch)
            let value = try Self.savingRefreshedSession(from: activeEngine, for: account, keychain: keychain, lock: lock) {
                try operation(captured)
            }
            let snapshot = try Self.loadUnlockedSnapshot(from: activeEngine)
            if folderMutation != nil, try keychain.loadAccountMetadata() != account {
                throw FfiError.SignedOut
            }
            return (value, snapshot)
        }

        if let trashMoveToken {
            pendingTrashMoves.removeAll { $0.token == trashMoveToken }
        }
        if epoch == sessionEpoch && status == .unlocked {
            let isolated = startedAlone && mutation == mutationSequence
                && !syncInProgress && syncCount == completedSyncCount
                && stamp == confirmedItemsStamp && lastSyncAt == result.snapshot.lastSyncAt
            let source = isolated ? publication(result.value) : .refresh
            let verified = source.verified(previous: previousWitness, current: result.snapshot.witness)
            if applyUnlockedSnapshot(result.snapshot, source: verified) {
                didPublish(result.value)
            }
            await syncCredentialIdentitiesIfUnlocked()
            if recordsUserActivity {
                recordUserActivity()
            }
        }
        if folderMutation != nil, epoch != sessionEpoch || status != .unlocked {
            throw status == .signedOut ? FfiError.SignedOut : FfiError.VaultLocked
        }
        return result.value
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

    public func appDidBecomeActive() {
        startAutomaticRefresh(.activation)
    }

    func settleAutomaticSync() async {
        while let run = automaticSyncRun {
            await run.task.value
        }
    }

    private func startAutomaticRefresh(_ trigger: AutomaticRefreshTrigger) {
        guard automaticSyncEnabled, !isDeletingTrash else {
            return
        }
        guard bootstrapsInFlight == 0 else {
            deferAutomaticRefreshUntilBootstrapReturns(trigger)
            return
        }
        guard trigger.allows(status) else {
            return
        }
        let epoch = sessionEpoch
        if let run = automaticSyncRun, run.epoch == epoch {
            return
        }
        let previous = automaticSyncRun?.task
        automaticSyncRunCounter &+= 1
        let token = automaticSyncRunCounter
        let task = Task { [weak self] in
            await previous?.value
            await self?.runAutomaticRefresh(trigger, epoch: epoch, token: token)
        }
        automaticSyncRun = (epoch, token, task)
    }

    private func runAutomaticRefresh(_ trigger: AutomaticRefreshTrigger, epoch: UInt64, token: UInt64) async {
        if bootstrapsInFlight > 0 {
            deferAutomaticRefreshUntilBootstrapReturns(trigger)
        } else if automaticSyncEnabled, epoch == sessionEpoch, trigger.allows(status) {
            _ = try? await refreshIfChanged()
        }
        if automaticSyncRun?.token == token {
            automaticSyncRun = nil
        }
    }

    private func deferAutomaticRefreshUntilBootstrapReturns(_ trigger: AutomaticRefreshTrigger) {
        automaticRefreshAfterBootstrap = automaticRefreshAfterBootstrap.map { $0.merged(with: trigger) } ?? trigger
    }

    private func finishBootstrap() {
        bootstrapsInFlight -= 1
        guard bootstrapsInFlight == 0, let trigger = automaticRefreshAfterBootstrap else {
            return
        }
        automaticRefreshAfterBootstrap = nil
        startAutomaticRefresh(trigger)
    }

    private func armAutomaticSyncTimer() {
        cancelAutomaticSyncTimer()
        guard automaticSyncEnabled, status == .unlocked else {
            return
        }
        let epoch = sessionEpoch
        let sleep = clock.sleep
        let interval = Self.automaticSyncInterval
        automaticSyncTimerTask = Task { [weak self] in
            while true {
                do {
                    try await sleep(interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, epoch == self.sessionEpoch else {
                    return
                }
                self.startAutomaticRefresh(.timer)
            }
        }
    }

    private func cancelAutomaticSyncTimer() {
        automaticSyncTimerTask?.cancel()
        automaticSyncTimerTask = nil
    }

    public func refreshCredentialIdentities() async {
        await syncCredentialIdentitiesIfUnlocked()
    }

    public func reloadItemsFromSharedStorage() throws {
        let activeEngine = try requireUnlockedEngine()
        let read = try Self.itemReads.read(from: activeEngine)
        let authoritative = confirmItems(
            stamp: read.stamp,
            witness: read.witness,
            active: read.items.filter { $0.deletedDate == nil },
            trashed: read.items.filter { $0.deletedDate != nil }
        )
        publishItemCollections(source: authoritative ? .refresh : .optimistic)
    }

    private func reloadUnlockedSnapshot(epoch: UInt64) async {
        guard let activeEngine = engine,
              let snapshot = try? await runBlocking({ try Self.loadUnlockedSnapshot(from: activeEngine) }),
              epoch == sessionEpoch,
              status == .unlocked
        else {
            return
        }
        applyUnlockedSnapshot(snapshot)
    }

    private func confirmItems(
        stamp: UInt64,
        witness: ItemReadWitness?,
        active: [FfiVaultItem],
        trashed: [FfiVaultItem]
    ) -> Bool {
        guard stamp > confirmedItemsStamp else {
            return false
        }
        confirmedItemsStamp = stamp
        confirmedWitness = witness
        confirmedItems = active
        confirmedDeletedItems = trashed
        return true
    }

    private func syncCredentialIdentitiesIfUnlocked() async {
        guard status == .unlocked, let activeEngine = engine else {
            return
        }
        let generation = sessionGeneration
        let epoch = sessionEpoch
        let hidden = quarantinedPasskeyFingerprints
        try? await credentialIdentitySyncService.sync(frecency: frecency, loadingItems: {
            try await BlockingWork.run {
                try generation.require(epoch)
                let live = try activeEngine.listAllItems().filter { $0.deletedDate == nil }
                return PasskeyRegistrationLedger.withoutCredentials(matching: hidden, in: live)
            }
        })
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
        idleTimerResetCount &+= 1
        let sleep = clock.sleep
        idleLockTask = Task { [weak self] in
            do {
                try await sleep(.seconds(timeout))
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

    @discardableResult
    private func applyUnlockedSnapshot(_ snapshot: UnlockedSnapshot, source: ItemPublication = .refresh) -> Bool {
        let authoritative = confirmItems(
            stamp: snapshot.itemsStamp,
            witness: snapshot.witness,
            active: snapshot.items,
            trashed: snapshot.deletedItems
        )
        publishItemCollections(source: authoritative ? source : .optimistic)
        if snapshot.itemsStamp > confirmedSnapshotStamp {
            confirmedSnapshotStamp = snapshot.itemsStamp
            folders = snapshot.folders
            profile = snapshot.profile
            lastSyncAt = snapshot.lastSyncAt
            watchtowerReport = snapshot.watchtowerReport
        }
        return authoritative
    }

    private func publishItemCollections(
        source: ItemPublication = .optimistic,
        invalidating movingID: String? = nil
    ) {
        var active = confirmedItems
        var trashed = confirmedDeletedItems
        let epoch = sessionEpoch
        for move in pendingTrashMoves where move.epoch == epoch {
            let current = active.first { $0.id == move.id } ?? trashed.first { $0.id == move.id }
            active.removeAll { $0.id == move.id }
            trashed.removeAll { $0.id == move.id }
            guard var moved = current else {
                continue
            }
            switch move.kind {
            case .moveToTrash(let deletedDate):
                moved.deletedDate = moved.deletedDate ?? deletedDate
                trashed.append(moved)
            case .restore:
                moved.deletedDate = nil
                active.append(moved)
            case .purge:
                continue
            }
        }
        setItemCollections(active: active, trashed: trashed, source: source, invalidating: movingID)
    }

    private static func publishedChange(
        from previous: FfiVaultItem,
        to current: FfiVaultItem,
        source: ItemPublication
    ) -> FfiItemChange {
        switch source {
        case .optimistic:
            return previous.deletedDate == current.deletedDate ? .unchanged : .content
        case .unchangedCheck, .readOnly:
            return .unchanged
        case .localWrite(let itemId):
            guard let itemId, current.id.utf8.elementsEqual(itemId.utf8) else { return .unchanged }
        case .refresh:
            break
        }
        return classifyItemChange(previous: previous, current: current, authoritative: true)
    }

    private func setItemCollections(
        active: [FfiVaultItem],
        trashed: [FfiVaultItem],
        source: ItemPublication = .optimistic,
        invalidating movingID: String? = nil
    ) {
        var next: [String: PublishedItemIdentity] = [:]
        var seen = Set<String>()

        for (incoming, isTrashed) in [(active, false), (trashed, true)] {
            let previous = isTrashed ? deletedItems : items
            for (index, item) in incoming.enumerated() where !item.id.isEmpty {
                guard seen.insert(item.id).inserted else {
                    next.removeValue(forKey: item.id)
                    continue
                }
                var approval: UInt64?
                var retainedSummary: VaultItemSubtitle.NoteSummary?
                var environmentGeneration: UInt64?
                var folderGeneration: UInt64?
                if item.id != movingID, var old = itemIdentity(for: item.id), old.inTrash == isTrashed,
                   previous.indices.contains(old.index) {
                    let prior = previous[old.index]
                    switch Self.publishedChange(from: prior, to: item, source: source) {
                    case .unchanged:
                        old.index = index
                        next[item.id] = old
                        continue
                    case .metadataOnly:
                        approval = old.approval
                        retainedSummary = old.noteSummary
                    case .content:
                        break
                    }
                    environmentGeneration = old.environment?.generation
                    if let folder = prior.folderId, item.folderId?.utf8.elementsEqual(folder.utf8) == true {
                        folderGeneration = old.environment?.folderGeneration
                    }
                }
                lastItemGeneration &+= 1
                let summary = retainedSummary ?? VaultItemSubtitle.NoteSummary(item)
                var environment: PublishedItemIdentity.Environment?
                if !isTrashed, case .environment = summary {
                    environment = PublishedItemIdentity.Environment(
                        generation: environmentGeneration ?? lastItemGeneration,
                        folderGeneration: folderGeneration ?? lastItemGeneration
                    )
                }
                next[item.id] = PublishedItemIdentity(
                    generation: lastItemGeneration,
                    approval: approval ?? lastItemGeneration,
                    noteSummary: summary,
                    environment: environment,
                    index: index,
                    inTrash: isTrashed
                )
            }
        }

        itemIdentities = next
        items = active
        deletedItems = trashed
    }

    private func clearDecryptedCollections() {
        pendingTrashMoves = []
        trashMoveTails = [:]
        confirmedItems = []
        confirmedDeletedItems = []
        confirmedWitness = nil
        setItemCollections(active: [], trashed: [])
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
        let session = accountSession

        let resolved = try await runBlocking { () -> (engine: any FfiVaultEngineProtocol, metadata: KeychainAccountMetadata) in
            guard let metadata = try keychain.loadAccountMetadata() else {
                throw FfiError.SignedOut
            }
            let opened = try factory(dbPath, metadata.baseUrl, metadata.deviceId, deviceName)
            if opened.status() == .signedOut {
                throw FfiError.SignedOut
            }
            return (opened, metadata)
        }

        guard session == accountSession else {
            return resolved.engine
        }
        if let installed = engine {
            return installed
        }
        engine = resolved.engine
        activeEngineBaseUrl = resolved.metadata.baseUrl
        sessionAccount = resolved.metadata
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

    private func runBlocking<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await BlockingWork.run(operation)
    }

    private func runSessionBound<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        do {
            return try await runBlocking(operation)
        } catch is SessionSuperseded {
            throw status == .signedOut ? FfiError.SignedOut : FfiError.VaultLocked
        }
    }

    private nonisolated static func savingRefreshedSession<T>(
        from engine: any FfiVaultEngineProtocol,
        for account: KeychainAccountMetadata?,
        keychain: KeychainStore,
        lock: UserKeyMutationLock,
        _ operation: () throws -> T
    ) throws -> T {
        let value: T
        do {
            value = try operation()
        } catch {
            try? saveRefreshedSession(from: engine, for: account, keychain: keychain, lock: lock)
            throw error
        }
        try saveRefreshedSession(from: engine, for: account, keychain: keychain, lock: lock)
        return value
    }

    private nonisolated static func saveRefreshedSession(
        from engine: any FfiVaultEngineProtocol,
        for account: KeychainAccountMetadata?,
        keychain: KeychainStore,
        lock: UserKeyMutationLock
    ) throws {
        guard let tokens = try engine.exportSessionForKeystore() else {
            return
        }
        try lock.withLock {
            guard let account, try keychain.loadAccountMetadata() == account else {
                return
            }
            try keychain.saveSessionTokens(tokens)
        }
    }

    private nonisolated static func adoptStoredSession(
        on engine: any FfiVaultEngineProtocol,
        for account: KeychainAccountMetadata?,
        keychain: KeychainStore,
        lock: UserKeyMutationLock
    ) throws {
        let stored = try lock.withLock { () -> FfiSessionTokens? in
            guard let account, try keychain.loadAccountMetadata() == account else {
                return nil
            }
            return try keychain.loadSessionTokens()
        }
        guard let stored, (try? engine.exportSessionForKeystore()) != stored else {
            return
        }
        try engine.attachSession(tokens: stored)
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
        let read = try itemReads.read(from: engine)
        let allItems = read.items
        let activeItems = allItems.filter { $0.deletedDate == nil }
        let trashedItems = allItems.filter { $0.deletedDate != nil }
        let folders = try engine.listFolders()
        let profile = try engine.profile()
        let lastSync = try lastSyncDate(from: engine)
        let report = RealCoffeeCore.analyzeVault(activeItems)
        return UnlockedSnapshot(
            itemsStamp: read.stamp,
            witness: read.witness,
            items: activeItems,
            deletedItems: trashedItems,
            folders: folders,
            profile: profile,
            lastSyncAt: lastSync,
            watchtowerReport: report
        )
    }
}

private enum AutomaticRefreshTrigger {
    case activation
    case unlock
    case timer

    func allows(_ status: VaultStatus) -> Bool {
        switch self {
        case .activation:
            status != .signedOut
        case .unlock, .timer:
            status == .unlocked
        }
    }

    func merged(with other: AutomaticRefreshTrigger) -> AutomaticRefreshTrigger {
        self == .activation || other == .activation ? .activation : self
    }
}

#if os(macOS)
struct KeyHandoffIntake: Sendable {
    let engine: any FfiVaultEngineProtocol
    let keychain: KeychainStore
    let epoch: UInt64
    let lockMark: UInt64
    let relocks: UInt64
    let syncs: UInt64
}

extension VaultStore {
    public var keyHandoffAccount: KeychainAccountMetadata? {
        status == .signedOut || engine == nil ? nil : sessionAccount
    }

    public func postKeyOffer() {
        crossProcessNotifier?.post(.keyOffered, origin: signalOrigin)
    }

    public func observeKeyOffers(_ handler: @escaping @MainActor () -> Void) {
        guard let crossProcessNotifier else {
            return
        }
        let origin = signalOrigin
        crossProcessObservations.append(
            crossProcessNotifier.observe(.keyOffered) { delivered in
                guard delivered != origin else {
                    return
                }
                MainActor.assumeIsolated { handler() }
            }
        )
    }

    public func rebroadcastLock() {
        broadcastLock()
    }

    func noteKeyGiven() {
        keyGivenSinceLockSignal = true
    }

    func giveKey(for account: KeychainAccountMetadata) throws -> KeyHandoffSecret {
        guard status == .unlocked, let activeEngine = engine, sessionAccount == account else {
            throw KeyHandoffError.refused
        }
        var bytes = try activeEngine.exportUserKeyForKeystore()
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        guard !bytes.isEmpty else {
            throw KeyHandoffError.refused
        }
        return KeyHandoffSecret(copying: bytes)
    }

    func beginKeyIntake(for account: KeychainAccountMetadata, lockMark: UInt64? = nil) -> KeyHandoffIntake? {
        guard status == .locked,
              locksInFlight == 0,
              let activeEngine = engine,
              sessionAccount == account,
              lockMark.map({ $0 == lockArrivals }) ?? true
        else {
            return nil
        }
        return KeyHandoffIntake(
            engine: activeEngine,
            keychain: keychainStore,
            epoch: sessionEpoch,
            lockMark: lockArrivals,
            relocks: engineRelocks,
            syncs: completedSyncCount
        )
    }

    nonisolated static func takeKey(_ key: KeyHandoffSecret, into intake: KeyHandoffIntake) throws -> UnlockedSnapshot? {
        var bytes = key.withUnsafeBytes { Data($0) }
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        try intake.engine.unlockWithUserKey(bytes: bytes)
        do {
            try ensureSessionAttached(on: intake.engine, keychain: intake.keychain)
            return try loadUnlockedSnapshot(from: intake.engine)
        } catch {
            return nil
        }
    }

    func completeKeyIntake(_ intake: KeyHandoffIntake, snapshot: UnlockedSnapshot?) -> Bool {
        guard let snapshot,
              intake.epoch == sessionEpoch,
              intake.lockMark == lockArrivals,
              locksInFlight == 0,
              status == .locked,
              engine === intake.engine,
              intake.relocks == engineRelocks
        else {
            relockUnlessUnlocked(intake.engine)
            return false
        }
        status = .unlocked
        applyUnlockedSnapshot(snapshot)
        scheduleIdleAutoLockTimer()
        armAutomaticSyncTimer()
        startAutomaticRefresh(.unlock)
        let epoch = sessionEpoch
        let stale = completedSyncCount != intake.syncs
        Task { [weak self] in
            if stale {
                await self?.reloadUnlockedSnapshot(epoch: epoch)
            }
            await self?.syncCredentialIdentitiesIfUnlocked()
        }
        return true
    }
}
#endif
