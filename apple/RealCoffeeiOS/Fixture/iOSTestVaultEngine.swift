#if DEBUG
import Foundation
import RealCoffeeKit

final class iOSTestVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()

    var currentStatus: FfiVaultStatus = .signedOut
    var storedProfile: FfiVaultProfile?
    var websiteIconAccount: KeychainAccountMetadata?
    var storedLastSyncAtMs: Int64?
    private var localChanges: UInt64 = 0
    var storedItems: [FfiVaultItem] = [] {
        didSet { localChanges &+= 1 }
    }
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
    var beforeSoftDelete: (@Sendable () throws -> Void)?
    private var snapshotGate: (@Sendable () throws -> Void)?

    private(set) var lastRememberFlag: Bool?
    private(set) var lastTwoFactorCode: String?
    private(set) var lockCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var deleteItemCallCount = 0
    private(set) var unlockWithUserKeyCallCount = 0
    private(set) var verifyMasterPasswordCallCount = 0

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
        withLock { currentStatus }
    }

    func signIn(
        email: String,
        masterPassword: String,
        twoFactorCodeOpt: String?,
        twoFactorProviderOpt: FfiTwoFactorProvider?,
        remember: Bool
    ) throws -> FfiSignInOutcome {
        try withLock {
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
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            syncCallCount += 1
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

    func syncIfChanged() throws -> FfiSyncIfChangedOutcome {
        .synced(summary: try sync())
    }

    func holdNextSnapshot(_ gate: @escaping @Sendable () throws -> Void) {
        withLock { snapshotGate = gate }
    }

    func lastSyncAtMs() throws -> Int64? {
        let (date, gate) = try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            defer { snapshotGate = nil }
            return (storedLastSyncAtMs, snapshotGate)
        }
        try gate?()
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

    func peerDataVersion() -> Int64? { 1 }

    func localChangeCount() -> UInt64? {
        withLock { localChanges }
    }

    func listAllItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            return storedItems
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
        try withLock {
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
                sshKey: nil,
                passwordHistory: [],
                collectionIds: [],
                revisionDate: "2026-12-05T00:00:00Z",
                creationDate: "2026-12-05T00:00:00Z",
                deletedDate: nil
            )
            let derived = Self.derivingApiCredential(created)
            storedItems.append(derived)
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
        try beforeSoftDelete?()
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        try withLock {
            try requireUnlocked()
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = nil
            return storedItems[index]
        }
    }

    func deleteItem(id: String, expectedEpoch: UInt64?) throws {
        try withLock {
            try requireUnlocked()
            deleteItemCallCount += 1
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

    func deleteFolder(folder: FfiVaultFolder, expectedEpoch: UInt64?) throws {
        try withLock {
            try requireUnlocked()
            guard let index = storedFolders.firstIndex(of: folder) else {
                throw FfiError.Conflict(message: "stale folder")
            }
            storedFolders.remove(at: index)
            for index in storedItems.indices where storedItems[index].folderId == folder.id {
                storedItems[index].folderId = nil
            }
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

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func assertPasskey(request: FfiAssertPasskeyRequest, expectedEpoch: UInt64?) throws -> FfiAssertPasskeyOutcome {
        throw FfiError.InvalidInput(message: "passkey not implemented in mock")
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        try withLock {
            try requireUnlocked()
            return []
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
#endif
