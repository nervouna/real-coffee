import AppKit
import AuthenticationServices
import Foundation
import Security
import RealCoffeeKit

final class TestKeychainBackend: KeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [KeychainLookupQuery: KeychainWriteRequest] = [:]

    func save(_ request: KeychainWriteRequest) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = KeychainLookupQuery(
            service: request.service,
            account: request.account,
            accessGroup: request.accessGroup
        )
        storage[key] = request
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
    }

    var itemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage.count
    }

    var authenticationGate: (@Sendable () throws -> Void)?

    func loadAuthenticated(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        try authenticationGate?()
        return try load(query)
    }

    private var biometryOnlyReads: [String] = []

    var biometryOnlyReadReasons: [String] {
        lock.withLock { biometryOnlyReads }
    }

    func loadWithBiometricsOnly(_ query: KeychainLookupQuery, reason: String) throws -> Data? {
        lock.withLock { biometryOnlyReads.append(reason) }
        try authenticationGate?()
        return try load(query)
    }
}

final class TestBiometricAuthenticator: BiometricAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextResult: Result<Void, BiometricAuthError>
    private var calls = 0
    private var heldRead: DispatchSemaphore?

    var callCount: Int {
        lock.withLock { calls }
    }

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
            return nextResult
        }
        try result.get()
    }

    func holdNextRead() {
        lock.withLock {
            heldRead = DispatchSemaphore(value: 0)
        }
    }

    func releaseHeldRead(with result: Result<Void, BiometricAuthError>) {
        let held = lock.withLock {
            nextResult = result
            defer { heldRead = nil }
            return heldRead
        }
        held?.signal()
    }

    func gateKeychainRead() throws {
        let held = lock.withLock {
            calls += 1
            return heldRead
        }
        if let held {
            _ = held.wait(timeout: .now() + 10)
        }
        let result = lock.withLock { nextResult }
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

    func attach(to backend: TestKeychainBackend) {
        backend.authenticationGate = { [self] in try gateKeychainRead() }
    }
}

final class TrashMoveGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var isOpen = false
    private var entered = 0

    var enteredCount: Int {
        condition.withLock { entered }
    }

    func pass() {
        condition.lock()
        defer { condition.unlock() }
        entered += 1
        condition.broadcast()
        while !isOpen {
            condition.wait()
        }
    }

    func open() {
        condition.withLock {
            isOpen = true
            condition.broadcast()
        }
    }

    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while enteredCount < 1 {
            guard ContinuousClock.now < deadline else {
                throw POSIXError(.ETIMEDOUT)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class TestVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()

    var currentStatus: FfiVaultStatus = .signedOut
    var storedProfile: FfiVaultProfile?
    var websiteIconAccount: KeychainAccountMetadata?
    var storedLastSyncAtMs: Int64?
    private var localChanges: UInt64 = 0
    var storedItems: [FfiVaultItem] = [] {
        didSet { localChanges &+= 1 }
    }
    var unreadableItemIDs = Set<String>()
    var folderMembershipUnavailable = false
    private(set) var createdNewItems: [NewFfiVaultItem] = []
    var storedSshPrivateKeys: [String: String] = [:]
    var storedFolders: [FfiVaultFolder] = [] {
        didSet { localChanges &+= 1 }
    }
    var storedUserKey = Data(repeating: 0x3b, count: 64)
    var storedSessionTokens: FfiSessionTokens?
    var expectedMasterPassword = "MasterPassword!2026"
    var requireTwoFactorOnFirstSignIn = false
    var nextItemNumber = 100
    var nextFolderNumber = 100
    var trashMoveGate: TrashMoveGate?
    var trashReadGate: TrashMoveGate?
    var trashWriteGate: TrashMoveGate?
    var trashResponseGate: TrashMoveGate?
    var trashAccountChanged = false
    var trashReadGateIndex = 1
    var trashWriteGateIndex = 1
    var trashOutcomes: [String: FfiTrashOutcome] = [:]
    var syncFailure: FfiError?
    var sessionRefreshedBySync: FfiSessionTokens?
    private(set) var trashSyncEpochs: [UInt64] = []
    private(set) var ordinaryDeleteCallCount = 0
    var serverTrashDates: [String: (revision: String, deletion: String)] = [:]

    enum TrashEvent: Equatable {
        case read(String)
        case write(String)
    }

    private var deletionEvents: [TrashEvent] = []
    var trashEvents: [TrashEvent] { withLock { deletionEvents } }
    var trashReadIDs: [String] {
        trashEvents.compactMap { event in
            if case .read(let id) = event { return id }
            return nil
        }
    }

    var trashWriteIDs: [String] {
        trashEvents.compactMap { event in
            if case .write(let id) = event { return id }
            return nil
        }
    }

    var repromptGate: TrashMoveGate?
    var sshPrivateKeyGate: TrashMoveGate?
    var sessionTransitionGate: TrashMoveGate?
    private var editorSnapshotGate: TrashMoveGate?
    var nextCreateResponseFailure: FfiError?
    var nextEditorSnapshotFailure: FfiError?
    var trashMoveFailure: FfiError?

    private(set) var lastRememberFlag: Bool?
    private(set) var lastTwoFactorCode: String?
    private(set) var lockCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var unlockWithUserKeyCallCount = 0
    private(set) var verifyMasterPasswordCallCount = 0
    private(set) var sshPrivateKeyCallCount = 0

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lockState.lock()
        defer { lockState.unlock() }
        return try body()
    }

    func sessionEpoch() throws -> UInt64 { 0 }

    func matchesWebsiteIconAccount(baseUrl: String, email: String, userId: String, deviceId: String) -> Bool {
        let account = KeychainAccountMetadata(baseUrl: baseUrl, email: email, deviceId: deviceId)
        return withLock {
            currentStatus == .unlocked && websiteIconAccount == account
                && storedProfile?.id == userId && storedProfile?.email == email
        }
    }

    func status() -> FfiVaultStatus {
        sessionTransitionGate?.pass()
        return withLock { currentStatus }
    }

    func signIn(
        email: String,
        masterPassword: String,
        twoFactorCodeOpt: String?,
        twoFactorProviderOpt: FfiTwoFactorProvider?,
        remember: Bool
    ) throws -> FfiSignInOutcome {
        sessionTransitionGate?.pass()
        return try withLock {
            if email.isEmpty || masterPassword.isEmpty {
                throw FfiError.InvalidInput(message: "missing credentials")
            }
            lastRememberFlag = remember
            lastTwoFactorCode = twoFactorCodeOpt
            if requireTwoFactorOnFirstSignIn && twoFactorCodeOpt == nil {
                return .twoFactorRequired(
                    challenge: FfiTwoFactorChallenge(
                        providers: [.authenticator, .email],
                        providerDataJson: "{}",
                        error: "invalid_grant",
                        errorDescription: "Two factor required."
                    )
                )
            }
            if let code = twoFactorCodeOpt, code != "123456" {
                throw FfiError.Auth(message: "invalid 2FA code")
            }
            currentStatus = .unlocked
            expectedMasterPassword = masterPassword
            storedProfile = FfiVaultProfile(
                id: "user-1",
                name: "Alice",
                email: email,
                emailVerified: true,
                premium: true,
                masterPasswordHint: nil,
                culture: "en-US",
                twoFactorEnabled: requireTwoFactorOnFirstSignIn,
                securityStamp: nil,
                kdf: .pbkdf2(iterations: 600_000)
            )
            storedSessionTokens = FfiSessionTokens(
                accessToken: "access-token-1",
                tokenType: "Bearer",
                refreshToken: "refresh-token-1",
                twoFactorToken: remember ? "remember-token-1" : nil
            )
            return .unlocked
        }
    }

    func unlockWithPassword(masterPassword: String) throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard masterPassword == expectedMasterPassword else {
                throw FfiError.Auth(message: "invalid master password")
            }
            currentStatus = .unlocked
        }
    }

    func verifyMasterPassword(masterPassword: String) throws {
        repromptGate?.pass()
        try withLock {
            verifyMasterPasswordCallCount += 1
            switch currentStatus {
            case .signedOut:
                throw FfiError.SignedOut
            case .locked:
                throw FfiError.VaultLocked
            case .unlocked:
                guard masterPassword == expectedMasterPassword else {
                    throw FfiError.Auth(message: "invalid master password")
                }
            }
        }
    }

    func unlockWithUserKey(bytes: Data) throws {
        try withLock {
            unlockWithUserKeyCallCount += 1
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard bytes == storedUserKey else {
                throw FfiError.Auth(message: "invalid user key")
            }
            currentStatus = .unlocked
        }
    }

    func exportUserKeyForKeystore() throws -> Data {
        try withLock {
            switch currentStatus {
            case .signedOut: throw FfiError.SignedOut
            case .locked: throw FfiError.VaultLocked
            case .unlocked: return storedUserKey
            }
        }
    }

    func attachSession(tokens: FfiSessionTokens) throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            storedSessionTokens = tokens
        }
    }

    func exportSessionForKeystore() throws -> FfiSessionTokens? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedSessionTokens
        }
    }

    func lock() throws {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            lockCallCount += 1
            currentStatus = .locked
        }
    }

    func signOut() throws {
        withLock {
            currentStatus = .signedOut
            storedProfile = nil
            storedLastSyncAtMs = nil
            storedItems = []
            storedFolders = []
            storedSessionTokens = nil
        }
    }

    func sync() throws -> FfiSyncSummary {
        try sync(trashEpoch: nil)
    }

    func syncTrash(expectedEpoch: UInt64) throws -> FfiSyncSummary {
        try sync(trashEpoch: expectedEpoch)
    }

    private func sync(trashEpoch: UInt64?) throws -> FfiSyncSummary {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            if let trashEpoch {
                try requireUnlocked()
                guard trashEpoch == 0, !trashAccountChanged else { throw FfiError.SignedOut }
                trashSyncEpochs.append(trashEpoch)
            } else if let sessionRefreshedBySync {
                storedSessionTokens = sessionRefreshedBySync
            }
            syncCallCount += 1
            if let syncFailure { throw syncFailure }
            for index in storedItems.indices where storedItems[index].deletedDate != nil {
                guard let dates = serverTrashDates[storedItems[index].id] else { continue }
                storedItems[index].revisionDate = dates.revision
                storedItems[index].deletedDate = dates.deletion
            }
            localChanges &+= 1
            let nowMs: Int64 = 1_765_000_000_000
            storedLastSyncAtMs = nowMs
            return FfiSyncSummary(
                ciphers: UInt64(storedItems.count),
                folders: UInt64(storedFolders.count),
                collections: 0,
                syncedAtMs: nowMs
            )
        }
    }

    var reportsUnchanged = false

    func syncIfChanged() throws -> FfiSyncIfChangedOutcome {
        if reportsUnchanged {
            withLock { localChanges &+= 1 }
            return .unchanged(checkedAtMs: 1_765_000_000_000)
        }
        return .synced(summary: try sync())
    }

    func holdNextEditorSnapshot(at gate: TrashMoveGate) {
        withLock { editorSnapshotGate = gate }
    }

    func lastSyncAtMs() throws -> Int64? {
        let (date, gate) = try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            defer { editorSnapshotGate = nil }
            if let failure = nextEditorSnapshotFailure {
                nextEditorSnapshotFailure = nil
                throw failure
            }
            return (storedLastSyncAtMs, editorSnapshotGate)
        }
        gate?.pass()
        return date
    }

    func profile() throws -> FfiVaultProfile? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedProfile
        }
    }

    func listItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems.filter { $0.deletedDate == nil }
        }
    }

    func listDeletedItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems.filter { $0.deletedDate != nil }
        }
    }

    var peerVersion: Int64? = 1

    func peerDataVersion() -> Int64? {
        withLock { peerVersion }
    }

    func localChangeCount() -> UInt64? {
        withLock { localChanges }
    }

    func listAllItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems.filter { !unreadableItemIDs.contains($0.id) }
        }
    }

    func getItem(id: String) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let found = storedItems.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            return found
        }
    }

    func sshPrivateKey(id: String, expectedEpoch: UInt64?) throws -> String? {
        sshPrivateKeyGate?.pass()
        return try withLock {
            sshPrivateKeyCallCount += 1
            try requireUnlocked()
            return storedSshPrivateKeys[id]
        }
    }

    func listFolders() throws -> [FfiVaultFolder] {
        try withLock {
            try requireUnlocked()
            return storedFolders
        }
    }

    func getFolder(id: String) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            guard let found = storedFolders.first(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing folder \(id)")
            }
            return found
        }
    }

    func createItem(item: NewFfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            createdNewItems.append(item)
            nextItemNumber += 1
            let created = FfiVaultItem(
                id: "item-\(nextItemNumber)",
                organizationId: item.organizationId,
                folderId: item.folderId,
                cipherType: item.cipherType,
                name: item.name,
                notes: item.notes,
                favorite: item.favorite,
                reprompt: item.reprompt,
                fields: item.fields,
                login: item.login,
                secureNote: item.secureNote,
                card: item.card,
                identity: item.identity,
                sshKey: item.sshKey.map { FfiVaultSshKey(publicKey: $0.publicKey, keyFingerprint: $0.fingerprint) },
                passwordHistory: [],
                collectionIds: [],
                revisionDate: "2026-12-05T00:00:00Z",
                creationDate: "2026-12-05T00:00:00Z",
                deletedDate: nil
            )
            let derived = Self.derivingApiCredential(created)
            storedItems.append(derived)
            if let failure = nextCreateResponseFailure {
                nextCreateResponseFailure = nil
                throw failure
            }
            return derived
        }
    }

    private static func derivingApiCredential(_ item: FfiVaultItem) -> FfiVaultItem {
        var result = item
        result.isApiCredential = item.cipherType == .login && item.fields.contains {
            $0.name == "Real Coffee kind" && $0.fieldType == .text && $0.value == "api-credential"
        }
        let expires = item.fields.first {
            $0.fieldType == .text && $0.name?.caseInsensitiveCompare("Expires") == .orderedSame
        }?.value
        result.apiCredentialExpiry = result.isApiCredential ? expires : nil
        return result
    }

    private(set) var editedFieldSources: [UInt32?]?
    private(set) var editedUriSources: [UInt32?]?

    func updateEditedItem(
        item: FfiVaultItem,
        fieldSources: [UInt32?],
        uriSources: [UInt32?],
        expectedEpoch: UInt64?
    ) throws -> FfiVaultItem {
        try storeUpdate(item, fieldSources: fieldSources, uriSources: uriSources)
    }

    func updateItem(item: FfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try storeUpdate(item)
    }

    private func storeUpdate(
        _ item: FfiVaultItem,
        fieldSources: [UInt32?]? = nil,
        uriSources: [UInt32?]? = nil
    ) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == item.id }) else {
                throw FfiError.NotFound(message: "missing item \(item.id)")
            }
            let derived = Self.derivingApiCredential(item)
            storedItems[index] = derived
            editedFieldSources = fieldSources
            editedUriSources = uriSources
            return derived
        }
    }

    func softDeleteItem(id: String, expectedEpoch: UInt64?) throws {
        trashMoveGate?.pass()
        if let trashMoveFailure { throw trashMoveFailure }
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        trashMoveGate?.pass()
        if let trashMoveFailure { throw trashMoveFailure }
        return try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = nil
            return storedItems[index]
        }
    }

    func deleteTrashedItem(
        id: String, revisionDate: String, deletedDate: String, expectedEpoch: UInt64,
        cancellation: FfiTrashCancellation, authorization: FfiTrashAuthorization
    ) throws -> FfiTrashOutcome {
        guard !cancellation.isCancelled() else { return .stopped }
        try withLock {
            try requireUnlocked()
            guard expectedEpoch == 0 else { throw FfiError.SignedOut }
            deletionEvents.append(.read(id))
        }
        if trashReadIDs.count == trashReadGateIndex { trashReadGate?.pass() }
        trashMoveGate?.pass()
        guard !cancellation.isCancelled() else { return .stopped }
        guard authorization.isCurrent() else { return .unauthorized }
        if let trashMoveFailure { throw trashMoveFailure }
        let outcome: FfiTrashOutcome = try withLock {
            try requireUnlocked()
            guard let item = storedItems.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  item.revisionDate == revisionDate, item.deletedDate == deletedDate else { return .skipped }
            let result = trashOutcomes[id] ?? .deleted
            switch result {
            case .deleted, .unknown, .failed:
                guard !cancellation.isCancelled() else { return .stopped }
                deletionEvents.append(.write(id))
            case .unauthorized, .skipped, .stopped:
                break
            }
            return result
        }
        if trashWriteIDs.count == trashWriteGateIndex, trashWriteIDs.last == id { trashWriteGate?.pass() }
        if outcome == .deleted {
            try withLock {
                try requireUnlocked()
                storedItems.removeAll { $0.id.utf8.elementsEqual(id.utf8) }
            }
        }
        trashResponseGate?.pass()
        return outcome
    }

    func deleteItem(id: String, expectedEpoch: UInt64?) throws {
        withLock { ordinaryDeleteCallCount += 1 }
        trashMoveGate?.pass()
        if let trashMoveFailure { throw trashMoveFailure }
        try withLock {
            try requireUnlocked()
            storedItems.removeAll { $0.id == id }
        }
    }

    func renameFolder(folder: FfiVaultFolder, name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            guard let index = storedFolders.firstIndex(of: folder) else {
                throw FfiError.Conflict(message: "stale folder")
            }
            storedFolders[index].name = name
            return storedFolders[index]
        }
    }

    private func memberVersions(_ folderId: String) throws -> [Data] {
        guard !folderMembershipUnavailable else { throw FfiError.Storage(message: "membership unavailable") }
        let members = storedItems.filter { $0.folderId == folderId }.sorted { $0.id < $1.id }
        return members.map { Data("\($0.id)\0\($0.revisionDate ?? "")\0\($0.deletedDate ?? "")".utf8) }
    }

    func hasTrashSession() -> Bool {
        withLock {
            guard currentStatus == .unlocked, let tokens = storedSessionTokens else { return false }
            return !tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    func trashedItemIds(expectedEpoch: UInt64) throws -> [String] {
        try withLock {
            try requireUnlocked()
            guard !trashAccountChanged else { throw FfiError.SignedOut }
            return storedItems.compactMap { $0.deletedDate == nil ? nil : $0.id }
        }
    }

    func folderMemberVersions(folderId: String, expectedEpoch: UInt64) throws -> [Data] {
        try withLock {
            try requireUnlocked()
            return try memberVersions(folderId)
        }
    }

    func deleteFolderIfUnchanged(folder: FfiVaultFolder, members: [Data], expectedEpoch: UInt64) throws {
        try withLock {
            try requireUnlocked()
            guard try memberVersions(folder.id) == members else {
                throw FfiError.Conflict(message: "folder items changed")
            }
            try removeFolder(folder)
        }
    }

    func deleteFolder(folder: FfiVaultFolder, expectedEpoch: UInt64?) throws {
        try withLock {
            try requireUnlocked()
            try removeFolder(folder)
        }
    }

    private func removeFolder(_ folder: FfiVaultFolder) throws {
        guard let index = storedFolders.firstIndex(of: folder) else {
            throw FfiError.Conflict(message: "stale folder")
        }
        storedFolders.remove(at: index)
        for index in storedItems.indices where storedItems[index].folderId == folder.id {
            storedItems[index].folderId = nil
        }
    }

    func createFolder(name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            nextFolderNumber += 1
            let folder = FfiVaultFolder(
                id: "folder-\(nextFolderNumber)",
                name: name,
                creationDate: "2026-12-05T00:00:00Z",
                revisionDate: "2026-12-05T00:00:00Z"
            )
            storedFolders.append(folder)
            return folder
        }
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        try withLock {
            try requireUnlocked()
            return try RealCoffeeCore.findMatchingPasskeys(
                storedItems,
                rpId: rpId,
                allowCredentialIds: allowCredentialIds
            )
        }
    }

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        try withLock {
            try requireUnlocked()
            if !request.excludeCredentialIds.isEmpty {
                let excluded = try RealCoffeeCore.findMatchingPasskeys(
                    storedItems,
                    rpId: request.rpId,
                    allowCredentialIds: request.excludeCredentialIds
                )
                if !excluded.isEmpty {
                    throw FfiError.Conflict(message: "passkey already exists for excluded credential")
                }
            }
            var effectiveRequest = request
            if effectiveRequest.creationDate == nil {
                effectiveRequest.creationDate = Date.now.ISO8601Format()
            }
            let result = try RealCoffeeCore.createPasskeyCredential(effectiveRequest)
            if let targetItemId = effectiveRequest.targetItemId {
                guard let idx = storedItems.firstIndex(where: { $0.id == targetItemId && $0.deletedDate == nil }) else {
                    throw FfiError.NotFound(message: "missing item \(targetItemId)")
                }
                guard storedItems[idx].cipherType == .login else {
                    throw FfiError.InvalidInput(message: "passkeys require a login item")
                }
                var updated = storedItems[idx]
                var login = updated.login ?? FfiVaultLogin(
                    username: nil,
                    password: nil,
                    totp: nil,
                    uris: [],
                    passwordRevisionDate: nil,
                    fido2Credentials: []
                )
                if (login.username?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                   !effectiveRequest.userName.isEmpty {
                    login.username = effectiveRequest.userName
                }
                login.fido2Credentials.append(result.credential)
                updated.login = login
                storedItems[idx] = updated
                return FfiCreatePasskeyOutcome(item: updated, response: result)
            }

            nextItemNumber += 1
            let resolvedName = [
                effectiveRequest.itemName,
                effectiveRequest.rpName,
                effectiveRequest.rpId,
            ]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty } ?? effectiveRequest.rpId
            let created = FfiVaultItem(
                id: "item-\(nextItemNumber)",
                organizationId: nil,
                folderId: nil,
                cipherType: .login,
                name: resolvedName,
                notes: nil,
                favorite: false,
                reprompt: nil,
                fields: [],
                login: FfiVaultLogin(
                    username: effectiveRequest.userName.isEmpty ? nil : effectiveRequest.userName,
                    password: nil,
                    totp: nil,
                    uris: [FfiVaultLoginUri(uri: "https://\(effectiveRequest.rpId)", matchType: nil)],
                    passwordRevisionDate: nil,
                    fido2Credentials: [result.credential]
                ),
                secureNote: nil,
                card: nil,
                identity: nil,
                sshKey: nil,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: "2026-12-05T00:00:00Z",
                creationDate: "2026-12-05T00:00:00Z",
                deletedDate: nil
            )
            storedItems.append(created)
            return FfiCreatePasskeyOutcome(item: created, response: result)
        }
    }

    func assertPasskey(request: FfiAssertPasskeyRequest, expectedEpoch: UInt64?) throws -> FfiAssertPasskeyOutcome {
        try withLock {
            try requireUnlocked()
            let allowIds = request.credentialId.map { [$0] } ?? []
            let candidates = try RealCoffeeCore.findMatchingPasskeys(
                storedItems,
                rpId: request.rpId,
                allowCredentialIds: allowIds
            ).filter { entry in
                if let itemId = request.itemId {
                    return entry.itemId == itemId
                }
                return true
            }
            guard let chosen = candidates.first else {
                throw FfiError.NotFound(message: "matching passkey not found")
            }
            if request.credentialId == nil && candidates.count > 1 {
                throw FfiError.InvalidInput(message: "credential_id is required when multiple passkeys match")
            }
            let result = try RealCoffeeCore.assertPasskeyCredential(chosen.credential, request: request)
            guard let itemIdx = storedItems.firstIndex(where: { $0.id == chosen.itemId }) else {
                throw FfiError.NotFound(message: "missing item \(chosen.itemId)")
            }
            if result.counterUpdated {
                storedItems[itemIdx].login?.fido2Credentials[Int(chosen.credentialIndex)] = result.credential
            }
            return FfiAssertPasskeyOutcome(item: storedItems[itemIdx], response: result)
        }
    }

    private func requireUnlocked() throws {
        switch currentStatus {
        case .signedOut: throw FfiError.SignedOut
        case .locked: throw FfiError.VaultLocked
        case .unlocked: break
        }
    }
}

actor RecordingCredentialIdentityStore: CredentialIdentityStoreClient {
    private(set) var replacedIdentityCounts: [Int] = []
    private(set) var removeAllCount = 0
    private var holdsReplacements = false
    private var heldReplacement: CheckedContinuation<Void, Never>?

    var isHoldingReplacement: Bool {
        heldReplacement != nil
    }

    func holdReplacements() {
        holdsReplacements = true
    }

    func releaseReplacements() {
        holdsReplacements = false
        heldReplacement?.resume()
        heldReplacement = nil
    }

    func state() async -> CredentialIdentityStoreState {
        CredentialIdentityStoreState(isEnabled: true, supportsIncrementalUpdates: false)
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        let count = identities.count
        if holdsReplacements {
            await withCheckedContinuation { heldReplacement = $0 }
        }
        replacedIdentityCounts.append(count)
    }

    func removeAllCredentialIdentities() async throws {
        removeAllCount += 1
    }
}

struct TestStoreHarness {
    let store: VaultStore
    let engine: TestVaultEngine
    let keychainBackend: TestKeychainBackend
    let biometrics: TestBiometricAuthenticator
    let credentialIdentityStore: RecordingCredentialIdentityStore
    let pasteboard: NSPasteboard
    let tempDir: URL

    @MainActor
    static func make(
        engine: TestVaultEngine = TestVaultEngine(),
        keychainBackend: TestKeychainBackend = TestKeychainBackend(),
        biometrics: TestBiometricAuthenticator = TestBiometricAuthenticator(),
        userDefaults: UserDefaults? = nil
    ) -> TestStoreHarness {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-apptests-\(UUID().uuidString)", isDirectory: true)
        let pasteboard = NSPasteboard(name: .init(rawValue: "io.damao.realcoffee.apptest.\(UUID().uuidString)"))
        let storagePaths = StoragePaths(baseDirectory: tempDir, source: .custom)
        let environment = AppEnvironment(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            keychainService: "io.damao.realcoffee.apptest",
            keychainAccessGroup: nil,
            storagePaths: storagePaths
        )
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: keychainBackend
        )
        let clipboard = ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0)
        biometrics.attach(to: keychainBackend)
        let credentialIdentityStore = RecordingCredentialIdentityStore()
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: clipboard,
            userDefaults: userDefaults,
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: credentialIdentityStore)
        )
        return TestStoreHarness(
            store: store,
            engine: engine,
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            credentialIdentityStore: credentialIdentityStore,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
    }

    func cleanup() {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: tempDir)
    }
}

enum TestFixtures {
    static func login(
        id: String,
        name: String,
        username: String? = "alice",
        password: String? = "Str0ng!Pass#99",
        totp: String? = nil,
        uri: String? = nil,
        folderId: String? = nil,
        favorite: Bool = false,
        revisionDate: String? = nil,
        deletedDate: String? = nil,
        notes: String? = nil,
        fields: [FfiVaultField] = [],
        isApiCredential: Bool = false,
        apiCredentialExpiry: String? = nil
    ) -> FfiVaultItem {
        let uris = uri.map { [FfiVaultLoginUri(uri: $0, matchType: nil)] } ?? []
        return FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .login,
            name: name,
            notes: notes,
            favorite: favorite,
            reprompt: nil,
            fields: fields,
            login: FfiVaultLogin(
                username: username,
                password: password,
                totp: totp,
                uris: uris,
                passwordRevisionDate: nil,
                fido2Credentials: []
            ),
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: revisionDate,
            creationDate: nil,
            deletedDate: deletedDate,
            isApiCredential: isApiCredential,
            apiCredentialExpiry: apiCredentialExpiry
        )
    }

    static func secureNote(
        id: String,
        name: String,
        notes: String?,
        fields: [FfiVaultField] = [],
        folderId: String? = nil,
        favorite: Bool = false
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .secureNote,
            name: name,
            notes: notes,
            favorite: favorite,
            reprompt: nil,
            fields: fields,
            login: nil,
            secureNote: FfiVaultSecureNote(noteType: 0),
            card: nil,
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    static func sshKey(
        id: String,
        name: String,
        publicKey: String? = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakePublicKey",
        fingerprint: String? = "SHA256:fakeFingerprint",
        deletedDate: String? = nil
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .sshKey,
            name: name,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: nil,
            identity: nil,
            sshKey: FfiVaultSshKey(publicKey: publicKey, keyFingerprint: fingerprint),
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: deletedDate
        )
    }

    static func card(
        id: String,
        name: String,
        brand: String = "Visa",
        last4: String = "4242",
        folderId: String? = nil,
        favorite: Bool = false
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: folderId,
            cipherType: .card,
            name: name,
            notes: nil,
            favorite: favorite,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: FfiVaultCard(
                cardholderName: "Alice Example",
                brand: brand,
                number: "411111111111\(last4)",
                expMonth: "12",
                expYear: "2029",
                code: "123"
            ),
            identity: nil,
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    static func identity(
        id: String,
        name: String,
        firstName: String = "Alice",
        lastName: String = "Example"
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .identity,
            name: name,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: nil,
            identity: FfiVaultIdentity(
                title: "Ms",
                firstName: firstName,
                middleName: nil,
                lastName: lastName,
                address1: "1 Infinite Loop",
                address2: nil,
                address3: nil,
                city: "Cupertino",
                state: "CA",
                postalCode: "95014",
                country: "US",
                company: "Real Coffee",
                email: "alice@example.com",
                phone: "+1-555-0100",
                ssn: "123-45-6789",
                username: "alice",
                passportNumber: "P1234567",
                licenseNumber: "D9876543"
            ),
            sshKey: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }
}
