#if os(macOS)
import AppKit
typealias TestPasteboard = NSPasteboard
#elseif os(iOS)
import UIKit
typealias TestPasteboard = UIPasteboard
#endif
import Foundation
import Observation
import Testing
@testable import RealCoffeeKit

@MainActor
private func makeTestPasteboard() -> TestPasteboard {
    #if os(macOS)
    NSPasteboard(name: .init(rawValue: "io.damao.realcoffee.test.\(UUID().uuidString)"))
    #elseif os(iOS)
    UIPasteboard.withUniqueName()
    #endif
}

@MainActor
private func releaseTestPasteboard(_ pasteboard: TestPasteboard) {
    #if os(macOS)
    pasteboard.releaseGlobally()
    #elseif os(iOS)
    UIPasteboard.remove(withName: pasteboard.name)
    #endif
}

@MainActor
private func readPasteboardString(_ pasteboard: TestPasteboard) -> String? {
    #if os(macOS)
    pasteboard.string(forType: .string)
    #elseif os(iOS)
    pasteboard.string
    #endif
}

final class MockVaultEngine: FfiVaultEngineProtocol, @unchecked Sendable {
    private let lockState = NSLock()

    static func sshItem(_ id: String) -> FfiVaultItem {
        FfiVaultItem(
            id: id, organizationId: nil, folderId: nil, cipherType: .sshKey, name: id,
            notes: nil, favorite: false, reprompt: nil, fields: [], login: nil,
            secureNote: nil, card: nil, identity: nil,
            sshKey: FfiVaultSshKey(publicKey: nil, keyFingerprint: nil),
            passwordHistory: [], collectionIds: [], revisionDate: nil, creationDate: nil, deletedDate: nil
        )
    }

    var sshPrivateKeyGate: OneShotGate?
    var currentStatus: FfiVaultStatus = .signedOut
    var websiteIconAccount: KeychainAccountMetadata?
    var beforeWebsiteIconCheck: (@Sendable () -> Void)?
    var storedProfile: FfiVaultProfile?
    var storedLastSyncAtMs: Int64?
    private var localChanges: UInt64 = 0
    var storedItems: [FfiVaultItem] = [] {
        didSet { localChanges &+= 1 }
    }
    var storedSshPrivateKeys: [String: String] = [:]
    var storedFolders: [FfiVaultFolder] = [] {
        didSet { localChanges &+= 1 }
    }
    var storedUserKey = Data(repeating: 0x2a, count: 64)
    var storedSessionTokens: FfiSessionTokens?
    var expectedMasterPassword = "MasterPassword!2026"
    var requireTwoFactorOnFirstSignIn = false
    var signInGate: OneShotGate?
    var unlockGate: OneShotGate?
    var lockGate: OneShotGate?
    var userKeyGate: OneShotGate?
    var assertPasskeyGate: OneShotGate?
    var createItemGate: OneShotGate?
    var updateItemGate: OneShotGate?
    var redirectedItem: FfiVaultItem?
    var verifyGate: OneShotGate?
    var syncGate: OneShotGate?
    var syncFailure: FfiError?
    var sessionRefreshedBySync: FfiSessionTokens?
    var syncIfChangedGate: OneShotGate?
    var syncIfChangedFailure: FfiError?
    var serverItems: [FfiVaultItem]?
    private(set) var syncIfChangedCallCount = 0
    private(set) var sessionTokensSeenBySyncIfChanged: [FfiSessionTokens?] = []
    var softDeleteGate: OneShotGate?
    var softDeleteGates: [String: OneShotGate] = [:]
    private var nextListFoldersHold: OneShotGate?
    private var nextListFoldersFailure: FfiError?
    var folderWriteGate: OneShotGate?
    var restoreGate: OneShotGate?
    var deleteGate: OneShotGate?
    var trashMoveFailure: FfiError?
    var softDeleteFailure: FfiError?
    var createPasskeyFailure: FfiError?
    var assertPasskeyFailure: FfiError?
    private var trashMoveLog: [String] = []
    var sessionRefreshedByWrites: FfiSessionTokens?
    var createItemFailure: FfiError?
    var nextItemNumber = 100
    var nextFolderNumber = 100

    private var engineSessionEpoch: UInt64 = 0
    private var sessionExportHold: (gate: OneShotGate, matches: @Sendable (FfiSessionTokens?) -> Bool)?
    private(set) var createItemCallCount = 0
    private(set) var unlockWithUserKeyCalls: [Data] = []
    private(set) var exportUserKeyCallCount = 0
    private(set) var attachSessionCalls: [FfiSessionTokens] = []
    private(set) var lockCallCount = 0
    private(set) var signOutCallCount = 0
    private(set) var syncCallCount = 0
    private(set) var verifyMasterPasswordCallCount = 0
    private(set) var listPasskeysCallCount = 0
    private(set) var assertPasskeyCallCount = 0
    private(set) var createPasskeyCallCount = 0
    private(set) var sshPrivateKeyExpectedEpochs: [UInt64?] = []

    func holdNextListFolders(at gate: OneShotGate) {
        withLock { nextListFoldersHold = gate }
    }

    func failNextListFolders(with error: FfiError) {
        withLock { nextListFoldersFailure = error }
    }

    var trashMoveCalls: [String] {
        withLock { trashMoveLog }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lockState.lock()
        defer { lockState.unlock() }
        return try body()
    }

    func sessionEpoch() throws -> UInt64 {
        withLock { engineSessionEpoch }
    }

    func status() -> FfiVaultStatus {
        withLock { currentStatus }
    }

    func matchesWebsiteIconAccount(baseUrl: String, email: String, userId: String, deviceId: String) -> Bool {
        beforeWebsiteIconCheck?()
        let expected = KeychainAccountMetadata(baseUrl: baseUrl, email: email, deviceId: deviceId)
        return withLock {
            currentStatus == .unlocked && websiteIconAccount == expected && storedProfile?.id == userId
        }
    }

    func signIn(
        email: String,
        masterPassword: String,
        twoFactorCodeOpt: String?,
        twoFactorProviderOpt: FfiTwoFactorProvider?,
        remember: Bool
    ) throws -> FfiSignInOutcome {
        signInGate?.pass()
        return try withLock {
            if email.isEmpty || masterPassword.isEmpty {
                throw FfiError.InvalidInput(message: "missing credentials")
            }
            if requireTwoFactorOnFirstSignIn && twoFactorCodeOpt == nil {
                return .twoFactorRequired(
                    challenge: FfiTwoFactorChallenge(
                        providers: [.authenticator],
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
                twoFactorToken: remember ? "remember-2fa-token-1" : nil
            )
            return .unlocked
        }
    }

    func unlockWithPassword(masterPassword: String) throws {
        unlockGate?.pass()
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
        verifyGate?.pass()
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
        userKeyGate?.pass()
        try withLock {
            unlockWithUserKeyCalls.append(bytes)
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
            exportUserKeyCallCount += 1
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
            attachSessionCalls.append(tokens)
            storedSessionTokens = tokens
        }
    }

    func holdNextSessionExport(
        at gate: OneShotGate,
        when matches: @escaping @Sendable (FfiSessionTokens?) -> Bool = { _ in true }
    ) {
        withLock { sessionExportHold = (gate, matches) }
    }

    func exportSessionForKeystore() throws -> FfiSessionTokens? {
        let (tokens, hold) = try withLock { () -> (FfiSessionTokens?, OneShotGate?) in
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard let hold = sessionExportHold, hold.matches(storedSessionTokens) else {
                return (storedSessionTokens, nil)
            }
            sessionExportHold = nil
            return (storedSessionTokens, hold.gate)
        }
        hold?.pass()
        return tokens
    }

    func lock() throws {
        lockGate?.pass()
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            lockCallCount += 1
            engineSessionEpoch &+= 1
            currentStatus = .locked
        }
    }

    func signOut() throws {
        withLock {
            signOutCallCount += 1
            engineSessionEpoch &+= 1
            currentStatus = .signedOut
            storedProfile = nil
            storedLastSyncAtMs = nil
            storedItems = []
            storedFolders = []
            storedSessionTokens = nil
        }
    }

    func sync() throws -> FfiSyncSummary {
        syncGate?.pass()
        return try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard storedSessionTokens != nil else {
                throw FfiError.Auth(message: "missing session")
            }
            if let sessionRefreshedBySync {
                storedSessionTokens = sessionRefreshedBySync
            }
            if let syncFailure {
                throw syncFailure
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
        syncIfChangedGate?.pass()
        return try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            guard storedSessionTokens != nil else {
                throw FfiError.Auth(message: "missing session")
            }
            if let syncIfChangedFailure {
                throw syncIfChangedFailure
            }
            syncIfChangedCallCount += 1
            sessionTokensSeenBySyncIfChanged.append(storedSessionTokens)
            let nowMs: Int64 = 1_765_000_000_000
            guard let changed = serverItems else {
                localChanges &+= 1
                return .unchanged(checkedAtMs: nowMs)
            }
            serverItems = nil
            storedItems = changed
            storedLastSyncAtMs = nowMs
            return .synced(
                summary: FfiSyncSummary(
                    ciphers: UInt64(changed.count),
                    folders: UInt64(storedFolders.count),
                    collections: 0,
                    syncedAtMs: nowMs
                )
            )
        }
    }

    func lastSyncAtMs() throws -> Int64? {
        try withLock {
            guard currentStatus != .signedOut else {
                throw FfiError.SignedOut
            }
            return storedLastSyncAtMs
        }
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
    var peerWriteDuringRead = false

    func peerDataVersion() -> Int64? {
        withLock { peerVersion }
    }

    func localChangeCount() -> UInt64? {
        withLock { localChanges }
    }

    func listAllItems() throws -> [FfiVaultItem] {
        try withLock {
            try requireUnlocked()
            if peerWriteDuringRead {
                peerVersion = (peerVersion ?? 0) + 1
            }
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
        sshPrivateKeyGate?.pass()
        return try withLock {
            sshPrivateKeyExpectedEpochs.append(expectedEpoch)
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            return storedSshPrivateKeys[id]
        }
    }

    func listFolders() throws -> [FfiVaultFolder] {
        let hold = withLock {
            defer { nextListFoldersHold = nil }
            return nextListFoldersHold
        }
        hold?.pass()
        return try withLock {
            try requireUnlocked()
            if let failure = nextListFoldersFailure {
                nextListFoldersFailure = nil
                throw failure
            }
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
        createItemGate?.pass()
        return try withLock {
            createItemCallCount += 1
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let sessionRefreshedByWrites {
                storedSessionTokens = sessionRefreshedByWrites
            }
            if let createItemFailure {
                throw createItemFailure
            }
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
            storedItems.append(created)
            return created
        }
    }

    func updateItem(item: FfiVaultItem, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        updateItemGate?.pass()
        return try withLock {
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let returned = applyRedirectedWrite() { return returned }
            guard let index = storedItems.firstIndex(where: { $0.id == item.id }) else {
                throw FfiError.NotFound(message: "missing item \(item.id)")
            }
            storedItems[index] = item
            return item
        }
    }

    func softDeleteItem(id: String, expectedEpoch: UInt64?) throws {
        (softDeleteGate ?? softDeleteGates[id])?.pass()
        try withLock {
            trashMoveLog.append("softDelete:\(id)")
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let failure = softDeleteFailure ?? trashMoveFailure {
                throw failure
            }
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        }
    }

    func restoreItem(id: String, expectedEpoch: UInt64?) throws -> FfiVaultItem {
        restoreGate?.pass()
        return try withLock {
            trashMoveLog.append("restore:\(id)")
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let trashMoveFailure {
                throw trashMoveFailure
            }
            if let returned = applyRedirectedWrite() { return returned }
            guard let index = storedItems.firstIndex(where: { $0.id == id }) else {
                throw FfiError.NotFound(message: "missing item \(id)")
            }
            storedItems[index].deletedDate = nil
            return storedItems[index]
        }
    }

    private func applyRedirectedWrite() -> FfiVaultItem? {
        guard let redirectedItem else { return nil }
        if let index = storedItems.firstIndex(where: { $0.id.utf8.elementsEqual(redirectedItem.id.utf8) }) {
            storedItems[index] = redirectedItem
        } else {
            storedItems.append(redirectedItem)
        }
        return redirectedItem
    }

    func deleteItem(id: String, expectedEpoch: UInt64?) throws {
        deleteGate?.pass()
        try withLock {
            trashMoveLog.append("delete:\(id)")
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let trashMoveFailure {
                throw trashMoveFailure
            }
            storedItems.removeAll { $0.id == id }
        }
    }

    func createFolder(name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder {
        try withLock {
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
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

    func renameFolder(folder: FfiVaultFolder, name: String, expectedEpoch: UInt64?) throws -> FfiVaultFolder {
        folderWriteGate?.pass()
        return try withLock {
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            guard let index = storedFolders.firstIndex(of: folder) else {
                throw FfiError.Conflict(message: "stale folder")
            }
            storedFolders[index].name = name
            return storedFolders[index]
        }
    }

    func deleteFolder(folder: FfiVaultFolder, expectedEpoch: UInt64?) throws {
        folderWriteGate?.pass()
        try withLock {
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            guard let index = storedFolders.firstIndex(of: folder) else {
                throw FfiError.Conflict(message: "stale folder")
            }
            storedFolders.remove(at: index)
            for index in storedItems.indices where storedItems[index].folderId == folder.id {
                storedItems[index].folderId = nil
            }
        }
    }

    func listPasskeysForRp(rpId: String, allowCredentialIds: [Data]) throws -> [FfiVaultPasskeyEntry] {
        try withLock {
            listPasskeysCallCount += 1
            try requireUnlocked()
            return try findMatchingPasskeys(
                items: storedItems,
                rpId: rpId,
                allowCredentialIds: allowCredentialIds
            )
        }
    }

    func createPasskey(request: FfiCreatePasskeyRequest, expectedEpoch: UInt64?) throws -> FfiCreatePasskeyOutcome {
        try withLock {
            createPasskeyCallCount += 1
            try requireUnlocked()
            try requireSessionEpoch(expectedEpoch)
            if let createPasskeyFailure {
                throw createPasskeyFailure
            }
            if !request.excludeCredentialIds.isEmpty {
                let excluded = try findMatchingPasskeys(
                    items: storedItems,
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
            let result = try createPasskeyCredential(request: effectiveRequest)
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
        assertPasskeyGate?.pass()
        return try withLock {
            assertPasskeyCallCount += 1
            try requireUnlocked()
            if let assertPasskeyFailure {
                throw assertPasskeyFailure
            }
            let allowIds = request.credentialId.map { [$0] } ?? []
            let candidates = try findMatchingPasskeys(
                items: storedItems,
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
            let result = try assertPasskeyCredential(credential: chosen.credential, request: request)
            guard let itemIdx = storedItems.firstIndex(where: { $0.id == chosen.itemId }) else {
                throw FfiError.NotFound(message: "missing item \(chosen.itemId)")
            }
            if result.counterUpdated {
                try requireSessionEpoch(expectedEpoch)
                storedItems[itemIdx].login?.fido2Credentials[Int(chosen.credentialIndex)] = result.credential
            }
            return FfiAssertPasskeyOutcome(item: storedItems[itemIdx], response: result)
        }
    }

    private func requireSessionEpoch(_ expectedEpoch: UInt64?) throws {
        if let expectedEpoch, expectedEpoch != engineSessionEpoch {
            throw FfiError.VaultLocked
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

@Suite
struct VaultStoreTests {
    @Test
    func missingTrashRefreshSupportCannotFallBackToRegularSync() throws {
        let mock = MockVaultEngine()
        let engine: any FfiVaultEngineProtocol = mock
        let epoch = try engine.sessionEpoch()
        let unsupported = FfiError.Conflict(message: "Checked trash refresh is unavailable.")
        #expect(throws: unsupported) {
            try engine.syncTrash(expectedEpoch: epoch)
        }
        #expect(mock.syncCallCount == 0)
        #expect(mock.syncIfChangedCallCount == 0)
    }

    private func makeLoginItem(
        id: String,
        name: String,
        username: String?,
        password: String?,
        totp: String? = nil,
        uri: String? = nil
    ) -> FfiVaultItem {
        let uris = uri.map { [FfiVaultLoginUri(uri: $0, matchType: nil)] } ?? []
        return FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: name,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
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
            revisionDate: nil,
            creationDate: nil,
            deletedDate: nil
        )
    }

    @MainActor
    private func makeStore(
        engine: MockVaultEngine = MockVaultEngine(),
        keychainBackend: MockKeychainBackend = MockKeychainBackend(),
        biometrics: MockBiometricAuthenticator = MockBiometricAuthenticator(),
        pasteboard: TestPasteboard,
        tempDir: URL,
        userDefaults: UserDefaults? = nil
    ) -> VaultStore {
        let storagePaths = StoragePaths(baseDirectory: tempDir, source: .custom)
        let environment = AppEnvironment(
            appGroupIdentifier: AppEnvironment.defaultAppGroupIdentifier,
            keychainService: "io.damao.realcoffee.test",
            keychainAccessGroup: nil,
            storagePaths: storagePaths
        )
        let keychain = KeychainStore(
            service: environment.keychainService,
            accessGroup: environment.keychainAccessGroup,
            backend: keychainBackend
        )
        let clipboard = ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 30)
        biometrics.attach(to: keychainBackend)
        return VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: clipboard,
            userDefaults: userDefaults,
            engineFactory: { _, _, _, _ in engine }
        )
    }

    @Test
    @MainActor
    func signInTwoFactorLockAndBiometricUnlockFlow() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        engine.requireTwoFactorOnFirstSignIn = true
        engine.storedItems = [
            makeLoginItem(
                id: "login-1",
                name: "GitHub",
                username: "octocat",
                password: "password123",
                uri: "https://github.com"
            ),
        ]
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )

        #expect(store.status == .signedOut)

        let firstOutcome = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        if case .twoFactorRequired = firstOutcome {
        } else {
            Issue.record("expected twoFactorRequired on first sign-in attempt")
        }
        #expect(store.status == .signedOut)
        #expect(keychainBackend.itemCount == 0)

        let secondOutcome = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026",
            twoFactorCode: "123456",
            twoFactorProvider: .authenticator,
            rememberDevice: true
        )
        #expect(secondOutcome == .unlocked)
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)
        #expect(store.watchtowerReport?.totalLogins == 1)
        #expect(store.hasBiometricKeyStored)
        #expect(keychainBackend.itemCount == 3)

        try await store.lock()
        #expect(store.status == .locked)
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)
        #expect(store.folders.isEmpty)
        #expect(store.watchtowerReport == nil)
        #expect(engine.lockCallCount == 1)

        engine.storedSessionTokens = nil
        try await store.unlockWithBiometrics()
        #expect(biometrics.callCount == 1)
        #expect(biometrics.authenticateCallCount == 0)
        #expect(keychainBackend.authenticatedLoadReasons == [KeychainStore.userKeyUnlockReason])
        #expect(keychainBackend.plainLoadHistory.allSatisfy { $0.account != KeychainStore.userKeyAccount })
        #expect(engine.unlockWithUserKeyCalls == [engine.storedUserKey])
        #expect(engine.attachSessionCalls.count == 1)
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)
        #expect(store.watchtowerReport?.totalLogins == 1)
    }

    @Test
    @MainActor
    func cancelledBiometricsPreservesLockedState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeLoginItem(id: "1", name: "Example", username: "a", password: "pw"),
        ]
        let biometrics = MockBiometricAuthenticator()
        let store = makeStore(
            engine: engine,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()

        biometrics.nextResult = .failure(.cancelled)
        await #expect(throws: BiometricAuthError.cancelled) {
            try await store.unlockWithBiometrics()
        }
        #expect(store.status == .locked)
        #expect(store.items.isEmpty)
        #expect(engine.unlockWithUserKeyCalls.isEmpty)
    }

    @Test
    @MainActor
    func unlockWithPasswordAndSignOutClearEverything() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeLoginItem(id: "1", name: "Example", username: "a", password: "pw"),
        ]
        let keychainBackend = MockKeychainBackend()
        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        store.recordUsage(for: "1", at: Date(timeIntervalSince1970: 1_765_000_000))
        try await store.lock()

        try await store.unlockWithPassword("MasterPassword!2026")
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)

        try await store.signOut()
        #expect(store.status == .signedOut)
        #expect(store.items.isEmpty)
        #expect(store.folders.isEmpty)
        #expect(store.profile == nil)
        #expect(store.lastSyncAt == nil)
        #expect(store.watchtowerReport == nil)
        #expect(store.frecency.isEmpty)
        #expect(!store.hasBiometricKeyStored)
        #expect(keychainBackend.itemCount == 0)
        #expect(engine.signOutCallCount == 1)
    }

    @MainActor
    private func mostUsedOrder(_ store: VaultStore) -> [String] {
        VaultItemSort(key: .mostUsed, ascending: false)
            .sorted(store.items, usageCounts: store.frecency.mapValues { Int($0.useCount) })
            .map(\.id)
    }

    @Test
    @MainActor
    func copiesAndFillsEachRaiseAnItemInMostUsedOrderAndSignOutEmptiesTheCounts() async throws {
        let tempDir = makeStoreTempDir()
        let pasteboard = makeTestPasteboard()
        defer {
            releaseTestPasteboard(pasteboard)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let suite = "io.damao.realcoffee.tests.usage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = MockVaultEngine()
        engine.storedItems = [
            makeLoginItem(id: "alpha", name: "Alpha", username: "a", password: "p1"),
            makeLoginItem(id: "beta", name: "Beta", username: "b", password: "p2"),
            makeLoginItem(id: "gamma", name: "Gamma", username: "g", password: "p3"),
        ]
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir, userDefaults: defaults)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(mostUsedOrder(store) == ["alpha", "beta", "gamma"])

        _ = store.copySensitive("secret")
        #expect(store.frecency.isEmpty)

        _ = store.copySensitive("p3", forItemId: "gamma")
        #expect(mostUsedOrder(store) == ["gamma", "alpha", "beta"])

        store.recordUsage(for: "beta")
        store.recordUsage(for: "beta")
        #expect(mostUsedOrder(store) == ["beta", "gamma", "alpha"])

        try await store.signOut()
        #expect(store.frecency.isEmpty)
        #expect(defaults.object(forKey: "realcoffee.frecencyMap") == nil)
    }

    @Test
    @MainActor
    func sshPrivateKeyIsReadWithTheEngineSessionEpochOnlyWhileUnlocked() async throws {
        let tempDir = makeStoreTempDir()
        let pasteboard = makeTestPasteboard()
        defer {
            releaseTestPasteboard(pasteboard)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let engine = MockVaultEngine()
        engine.storedItems = [MockVaultEngine.sshItem("ssh"), MockVaultEngine.sshItem("other")]
        engine.storedSshPrivateKeys = ["ssh": "ssh-private-key-material"]
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        let engineEpoch = try engine.sessionEpoch()

        #expect(try await store.sshPrivateKey(forItemId: "ssh") == "ssh-private-key-material")
        #expect(try await store.sshPrivateKey(forItemId: "other") == nil)
        #expect(engine.sshPrivateKeyExpectedEpochs == [engineEpoch, engineEpoch])

        try await store.lock()
        await #expect(throws: FfiError.VaultLocked) {
            try await store.sshPrivateKey(forItemId: "ssh")
        }
        #expect(engine.sshPrivateKeyExpectedEpochs.count == 2)
    }

    @Test
    @MainActor
    func anOutdatedSnapshotDoesNotChangeTheRawWriteResult() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        var submitted = try #require(store.publishedItem(for: "first"))
        submitted.favorite.toggle()
        let gate = OneShotGate()
        defer { gate.open() }
        engine.holdNextListFolders(at: gate)
        let raw = Task { try await store.updateItem(submitted) }
        try await gate.waitUntilEntered()
        engine.storedItems[0].name = "Newer"
        try store.reloadItemsFromSharedStorage()
        let current = try #require(store.itemVersion(for: submitted.id))
        gate.open()
        let result = try await raw.value
        let delivered = result == submitted
        let retired = store.itemVersion(matching: result) == nil
        #expect(delivered)
        #expect(retired)
        #expect(store.itemVersion(for: submitted.id) == current)
    }

    @Test
    @MainActor
    func unobservedLocalChangesPreventSkippingAnUnrelatedByteComparison() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        engine.storedItems[0].reprompt = 1
        engine.storedItems[0].notes = "é"
        try store.reloadItemsFromSharedStorage()
        let initial = try #require(store.repromptVersion(for: "first"))
        engine.storedItems[0].notes = "e\u{301}"
        _ = try await store.createFolder(name: "Other")
        let afterFolder = try #require(store.repromptVersion(for: "first"))
        #expect(afterFolder != initial)
        engine.storedItems[0].notes = "é"
        let changed = try await store.refreshIfChanged()
        #expect(!changed)
        let afterCheck = try #require(store.repromptVersion(for: "first"))
        #expect(afterCheck != afterFolder)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func aFailedWriteCannotReuseAnOverlappingReadForPrivateValues(sync: Bool, lateSnapshot: Bool) async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        var ssh = MockVaultEngine.sshItem("ssh")
        ssh.reprompt = 1
        engine.storedItems.append(ssh)
        try store.reloadItemsFromSharedStorage()
        let olderGate = OneShotGate()
        defer { olderGate.open() }
        let older: Task<FfiVaultFolder, Error>?
        if lateSnapshot {
            engine.holdNextListFolders(at: olderGate)
            older = Task { try await store.createFolder(name: "Earlier") }
            try await olderGate.waitUntilEntered()
        } else {
            older = nil
        }
        let gate = OneShotGate()
        defer { gate.open() }
        if sync {
            engine.serverItems = engine.storedItems
            engine.syncIfChangedGate = gate
        } else {
            engine.updateItemGate = gate
        }
        let pending = Task {
            if sync {
                _ = try await store.refreshIfChanged()
            } else {
                _ = try await store.updateItem(ssh)
            }
        }
        try await gate.waitUntilEntered()
        if !lateSnapshot { try store.reloadItemsFromSharedStorage() }
        let failure = FfiError.Storage(message: "Synthetic folder read failure")
        engine.failNextListFolders(with: failure)
        engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        gate.open()
        await #expect(throws: failure) { try await pending.value }
        olderGate.open()
        _ = try await older?.value
        let stale = try #require(store.itemVersion(for: "ssh"))
        let rejected = (try? await store.sshPrivateKey(forItemId: "ssh")) == nil
        #expect(rejected)
        #expect(engine.sshPrivateKeyExpectedEpochs.isEmpty)
        let refreshed = try #require(store.itemVersion(for: "ssh"))
        #expect(refreshed != stale)
        let recovered = try await store.sshPrivateKey(forItemId: "ssh") != nil
        #expect(recovered)
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor
    func aDifferentReturnedIDCannotProveAnUnrelatedLocalWrite(cleanup: Bool, equivalent: Bool) async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        var opaque = MockVaultEngine.sshItem("ssh")
        opaque.reprompt = 1
        var owner = makeLoginItem(id: "é", name: "Owner", username: nil, password: nil)
        let handle = Data("synthetic".utf8)
        let ticket = store.beginPasskeyRegistration(
            userHandle: handle,
            attachesToExistingItem: true,
            now: Date(timeIntervalSince1970: 1_765_000_000)
        )
        defer { store.endPasskeyRegistration(ticket) }
        if cleanup {
            owner.login?.fido2Credentials = [
                FfiVaultFido2Credential(
                    credentialId: nil, keyType: nil, keyAlgorithm: nil, keyCurve: nil, keyValue: nil,
                    rpId: "example.invalid", userHandle: AutoFillCredentialMapper.encodeBase64Url(handle),
                    userName: nil, counter: nil, rpName: nil, userDisplayName: nil,
                    discoverable: nil, creationDate: ticket.creationDate
                ),
            ]
        } else {
            owner.deletedDate = "2026-12-01T00:00:00Z"
        }
        engine.storedItems = [owner, opaque]
        try store.reloadItemsFromSharedStorage()
        engine.redirectedItem = equivalent ? MockVaultEngine.sshItem("e\u{301}") : opaque
        let gate = OneShotGate()
        defer { gate.open() }
        if cleanup {
            engine.updateItemGate = gate
        } else {
            engine.restoreGate = gate
        }
        let task = Task {
            if cleanup {
                guard case .removed = await store.abandonPasskeyRegistration(ticket) else { return false }
            } else {
                _ = try await store.restoreItem(id: owner.id)
            }
            return true
        }
        try await gate.waitUntilEntered()
        let before = try #require(store.repromptVersion(for: opaque.id))
        gate.open()
        let returned = try await task.value
        #expect(returned)
        let after = try #require(store.repromptVersion(for: opaque.id))
        #expect(after != before)
    }

    @Test
    @MainActor
    func aPeerWriteBeforeThePrivateReadRequiresANewPublishedTarget() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        engine.storedItems.append(MockVaultEngine.sshItem("ssh"))
        try store.reloadItemsFromSharedStorage()
        let before = try #require(store.itemVersion(for: "ssh"))
        engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        engine.peerVersion = 2
        let rejected = (try? await store.sshPrivateKey(forItemId: "ssh")) == nil
        #expect(rejected)
        #expect(engine.sshPrivateKeyExpectedEpochs.isEmpty)
        let after = try #require(store.itemVersion(for: "ssh"))
        #expect(before != after)
        let recovered = try await store.sshPrivateKey(forItemId: "ssh") != nil
        #expect(recovered)
        engine.peerVersion = nil
        let unknown = (try? await store.sshPrivateKey(forItemId: "ssh")) == nil
        #expect(unknown)
        #expect(engine.sshPrivateKeyExpectedEpochs.count == 1)
    }

    @Test(arguments: ["peer", "sync", "mutation", "reload"])
    @MainActor
    func aDelayedPrivateReadCannotOutliveItsEvidence(_ change: String) async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        engine.storedItems.append(MockVaultEngine.sshItem("ssh"))
        engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        try store.reloadItemsFromSharedStorage()
        let gate = OneShotGate()
        defer { gate.open() }
        engine.sshPrivateKeyGate = gate
        let read = Task { (try? await store.sshPrivateKey(forItemId: "ssh")) != nil }
        try await gate.waitUntilEntered()
        switch change {
        case "peer":
            engine.peerVersion = 2
            engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        case "sync":
            _ = try await store.refreshIfChanged()
        case "mutation":
            _ = try await store.createFolder(name: "Other")
        default:
            try store.reloadItemsFromSharedStorage()
        }
        gate.open()
        let escaped = await read.value
        #expect(!escaped)
        let recovered = try await store.sshPrivateKey(forItemId: "ssh") != nil
        #expect(recovered)
    }

    @Test
    @MainActor
    func noPrivateReadDuringTheGapBetweenEngineSyncAndPublication() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        engine.storedItems.append(MockVaultEngine.sshItem("ssh"))
        try store.reloadItemsFromSharedStorage()
        let before = try #require(store.itemVersion(for: "ssh"))
        engine.serverItems = engine.storedItems
        engine.storedSshPrivateKeys["ssh"] = UUID().uuidString
        let gate = OneShotGate()
        defer { gate.open() }
        engine.holdNextListFolders(at: gate)
        let refresh = Task { try await store.refreshIfChanged() }
        try await gate.waitUntilEntered()
        #expect(store.itemVersion(for: "ssh") == before)
        let rejected = (try? await store.sshPrivateKey(forItemId: "ssh")) == nil
        #expect(rejected)
        #expect(engine.sshPrivateKeyExpectedEpochs.isEmpty)
        gate.open()
        #expect(try await refresh.value)
        let after = try #require(store.itemVersion(for: "ssh"))
        #expect(after != before)
        let recovered = try await store.sshPrivateKey(forItemId: "ssh") != nil
        #expect(recovered)
        engine.peerVersion = 2
        let changed = try await store.refreshIfChanged()
        #expect(!changed)
        let peer = try #require(store.itemVersion(for: "ssh"))
        #expect(peer != after)
    }

    @Test
    @MainActor
    func launchRemovesTheLegacyItemUseCountsKeyAndUseCountsSurviveRelaunchAndLock() async throws {
        let tempDir = makeStoreTempDir()
        let pasteboard = makeTestPasteboard()
        defer {
            releaseTestPasteboard(pasteboard)
            try? FileManager.default.removeItem(at: tempDir)
        }
        let suite = "io.damao.realcoffee.tests.usage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["alpha": 7], forKey: "realcoffee.itemUseCounts")
        let engine = MockVaultEngine()
        engine.storedItems = [makeLoginItem(id: "alpha", name: "Alpha", username: "a", password: "p1")]
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir, userDefaults: defaults)
        #expect(defaults.object(forKey: "realcoffee.itemUseCounts") == nil)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        _ = store.copySensitive("p1", forItemId: "alpha")
        try await store.lock()
        #expect(store.frecency["alpha"]?.useCount == 1)

        let relaunched = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir, userDefaults: defaults)
        #expect(relaunched.frecency["alpha"]?.useCount == 1)
    }

    @Test
    @MainActor
    func verifyMasterPasswordChecksTheUnlockedSessionWithoutChangingIt() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeLoginItem(id: "1", name: "Example", username: "a", password: "pw"),
        ]
        let keychainBackend = MockKeychainBackend()
        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await store.settleBiometricKeyOperations()
        let epoch = store.sessionEpoch
        let keychainItems = keychainBackend.itemCount
        let tokens = try engine.exportSessionForKeystore()

        await #expect(throws: FfiError.Auth(message: "invalid master password")) {
            try await store.verifyMasterPassword("WrongPassword")
        }
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)
        #expect(store.sessionEpoch == epoch)
        #expect(engine.lockCallCount == 0)

        try await store.verifyMasterPassword("MasterPassword!2026")
        #expect(store.status == .unlocked)
        #expect(store.sessionEpoch == epoch)
        #expect(engine.lockCallCount == 0)
        #expect(engine.verifyMasterPasswordCallCount == 2)
        #expect(keychainBackend.itemCount == keychainItems)
        #expect(try engine.exportSessionForKeystore() == tokens)

        try await store.lock()
        await #expect(throws: FfiError.VaultLocked) {
            try await store.verifyMasterPassword("MasterPassword!2026")
        }
        #expect(store.status == .locked)
        #expect(engine.verifyMasterPasswordCallCount == 2)
    }

    @Test
    @MainActor
    func verifyMasterPasswordFailsWhenTheSessionEndsWhileVerifying() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let gate = OneShotGate()
        engine.verifyGate = gate
        let verification = Task { @MainActor in
            try await store.verifyMasterPassword("MasterPassword!2026")
        }
        try await gate.waitUntilEntered()
        try await store.lock()
        gate.open()

        await #expect(throws: FfiError.VaultLocked) {
            try await verification.value
        }
        #expect(store.status == .locked)
    }

    @MainActor
    private func makeUnlockedBiometricStore(
        engine: MockVaultEngine,
        keychainBackend: MockKeychainBackend,
        biometrics: MockBiometricAuthenticator,
        pasteboard: TestPasteboard,
        tempDir: URL,
        userDefaults: UserDefaults? = nil,
        allowDevicePasscodeFallback: Bool = false
    ) async throws -> VaultStore {
        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: userDefaults
        )
        store.allowDevicePasscodeFallback = allowDevicePasscodeFallback
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await store.settleBiometricKeyOperations()
        return store
    }

    @Test
    @MainActor
    func verifyWithBiometricsSucceedsWithTheMatchingKeyWithoutChangingTheSession() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = try await makeUnlockedBiometricStore(
            engine: engine,
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        let epoch = store.sessionEpoch
        let writes = keychainBackend.writeHistory.count
        let deletes = keychainBackend.deleteHistory.count

        #expect(store.canVerifyWithBiometrics)
        try await store.verifyWithBiometrics(reason: "Confirm reveal")

        #expect(keychainBackend.biometryOnlyLoadReasons == ["Confirm reveal"])
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .unlocked)
        #expect(store.sessionEpoch == epoch)
        #expect(store.hasBiometricKeyStored)
        #expect(engine.lockCallCount == 0)
        #expect(engine.unlockWithUserKeyCalls.isEmpty)
        #expect(keychainBackend.writeHistory.count == writes)
        #expect(keychainBackend.deleteHistory.count == deletes)
    }

    @Test
    @MainActor
    func verifyWithBiometricsRejectsAStoredKeyThatDiffersFromTheUnlockedSession() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: MockBiometricAuthenticator(),
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        let foreignKey = Data(repeating: 0x55, count: 64)
        try store.keychainStore.saveUserKey(foreignKey)
        let writes = keychainBackend.writeHistory.count
        let deletes = keychainBackend.deleteHistory.count

        await #expect(throws: BiometricAuthError.failed(VaultStore.biometricKeyMismatchMessage)) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        #expect(keychainBackend.biometryOnlyLoadReasons == ["Confirm reveal"])
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .unlocked)
        #expect(keychainBackend.writeHistory.count == writes)
        #expect(keychainBackend.deleteHistory.count == deletes)
        #expect(keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.data == foreignKey)
    }

    @Test
    @MainActor
    func verifyWithBiometricsThrowsWhenNoKeyIsStored() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: MockBiometricAuthenticator(),
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        try keychainBackend.delete(
            KeychainLookupQuery(
                service: store.keychainStore.service,
                account: KeychainStore.userKeyAccount,
                accessGroup: store.keychainStore.accessGroup
            )
        )
        let writes = keychainBackend.writeHistory.count
        let deletes = keychainBackend.deleteHistory.count

        await #expect(throws: VaultStoreError.missingBiometricKey) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        #expect(keychainBackend.biometryOnlyLoadReasons == ["Confirm reveal"])
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .unlocked)
        #expect(keychainBackend.writeHistory.count == writes)
        #expect(keychainBackend.deleteHistory.count == deletes)
    }

    @Test
    @MainActor
    func verifyWithBiometricsThrowsWhenLocked() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: MockBiometricAuthenticator(),
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        try await store.lock()

        #expect(!store.canVerifyWithBiometrics)
        await #expect(throws: FfiError.VaultLocked) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        #expect(keychainBackend.biometryOnlyLoadReasons.isEmpty)
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .locked)
    }

    @Test
    @MainActor
    func verifyWithBiometricsFailsWhenTheSessionChangesDuringTheRead() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: MockBiometricAuthenticator(),
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        let epoch = store.sessionEpoch
        let gate = OneShotGate()
        keychainBackend.biometryOnlyGate = { gate.pass() }

        let verification = Task { @MainActor in
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        try await gate.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleBiometricKeyOperations()
        #expect(store.status == .unlocked)
        #expect(store.sessionEpoch != epoch)
        gate.open()

        await #expect(throws: FfiError.VaultLocked) {
            try await verification.value
        }
        #expect(store.status == .unlocked)
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
    }

    @Test(arguments: [BiometricAuthError.cancelled, BiometricAuthError.userFallback])
    @MainActor
    func verifyWithBiometricsSurfacesAnAbandonedPrompt(_ error: BiometricAuthError) async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        let writes = keychainBackend.writeHistory.count
        let deletes = keychainBackend.deleteHistory.count

        biometrics.nextResult = .failure(error)
        await #expect(throws: error) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .unlocked)
        #expect(store.hasBiometricKeyStored)
        #expect(keychainBackend.writeHistory.count == writes)
        #expect(keychainBackend.deleteHistory.count == deletes)
    }

    @Test
    @MainActor
    func verifyWithBiometricsUsesTheBiometryOnlyReadWhenDevicePasscodeFallbackIsOn() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults,
            allowDevicePasscodeFallback: true
        )
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSetOrDevicePasscode
        )

        #expect(store.canVerifyWithBiometrics)
        #expect(biometrics.availabilityQueries.last == false)
        try await store.verifyWithBiometrics(reason: "Confirm reveal")

        keychainBackend.biometryOnlyGate = { throw KeychainStoreError.osStatus(errSecInteractionNotAllowed) }
        await #expect(throws: KeychainStoreError.osStatus(errSecInteractionNotAllowed)) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }

        #expect(keychainBackend.biometryOnlyLoadReasons == ["Confirm reveal", "Confirm reveal"])
        #expect(keychainBackend.authenticatedLoadReasons.isEmpty)
        #expect(store.status == .unlocked)
    }

    @Test
    @MainActor
    func canVerifyWithBiometricsRequiresAnEnabledStoredKeyAndBiometryWithoutFallback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = try await makeUnlockedBiometricStore(
            engine: MockVaultEngine(),
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        #expect(store.canVerifyWithBiometrics)
        #expect(biometrics.availabilityQueries.last == false)

        biometrics.available = false
        #expect(!store.canVerifyWithBiometrics)
        biometrics.available = true

        store.isBiometricUnlockEnabled = false
        await store.settleBiometricKeyOperations()
        #expect(!store.canVerifyWithBiometrics)
        await #expect(throws: VaultStoreError.biometricsDisabled) {
            try await store.verifyWithBiometrics(reason: "Confirm reveal")
        }
        #expect(keychainBackend.biometryOnlyLoadReasons.isEmpty)
    }

    @Test
    @MainActor
    func idleAutoLockTimerLocksVaultAndClearsDecryptedItems() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        engine.storedItems = [
            makeLoginItem(id: "1", name: "Example", username: "a", password: "pw"),
        ]
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        store.idleAutoLockTimeoutSeconds = 0.05

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)

        _ = try await eventually { store.status == .locked ? true : nil }

        #expect(store.items.isEmpty)
        #expect(store.watchtowerReport == nil)
    }

    @Test
    @MainActor
    func searchFrecencyBoostTotpAndAutoCopyPreference() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let alpha = makeLoginItem(
            id: "alpha",
            name: "Service Alpha",
            username: "user",
            password: "pw-1",
            totp: "otpauth://totp/Example:alice@google.com?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&algorithm=SHA1&digits=8&period=30",
            uri: "https://alpha.example"
        )
        let beta = makeLoginItem(
            id: "beta",
            name: "Service Beta",
            username: "user",
            password: "pw-2",
            totp: nil,
            uri: "https://beta.example"
        )
        engine.storedItems = [alpha, beta]

        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        store.clipboardClearTimeoutSeconds = 0
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let domainHits = store.search(query: "service", contextUri: "https://beta.example/login")
        #expect(domainHits.first?.item.id == "beta")
        #expect(domainHits.first?.domainMatched == true)

        let now = Date()
        store.recordUsage(for: "beta", at: now)
        store.recordUsage(for: "beta", at: now)
        store.recordUsage(for: "beta", at: now)

        let frecencyHits = store.search(query: "service", contextUri: nil)
        #expect(frecencyHits.first?.item.id == "beta")

        let totp = try #require(try store.totpCode(for: alpha, timestampSecs: 59))
        #expect(totp.code == "94287082")
        #expect(try store.totpCode(for: beta, timestampSecs: 59) == nil)

        store.autoCopyTotp = false
        _ = try store.copyTotpIfEnabled(for: alpha, timestampSecs: 59)
        #expect(readPasteboardString(pasteboard) == nil)

        store.autoCopyTotp = true
        _ = try store.copyTotpIfEnabled(for: alpha, timestampSecs: 59)
        #expect(readPasteboardString(pasteboard) == "94287082")
        #if os(macOS)
        #expect(Set(pasteboard.types ?? []).contains(.concealed))
        #endif
    }

    @Test
    @MainActor
    func folderWritesRefreshSearchAndTheTwoItemCollectionsDespiteAnOlderSync() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let folder = try await store.createFolder(name: "Shared name")
        let other = try await store.createFolder(name: "Shared name")
        for index in engine.storedItems.indices {
            let destination = engine.storedItems[index].id == "first" ? other.id : folder.id
            engine.storedItems[index].folderId = destination
        }
        try store.reloadItemsFromSharedStorage()
        let gate = OneShotGate()
        defer { gate.open() }
        engine.holdNextListFolders(at: gate)
        let oldSync = Task { try await store.sync() }
        try await gate.waitUntilEntered()
        let renamed = try await store.renameFolder(folder, name: "RenamedFolder")
        #expect(renamed.id == folder.id)
        #expect(store.folders == [renamed, other])
        #expect(store.search(query: "RenamedFolder", includeDeleted: true).count == 3)
        await #expect(throws: FfiError.Conflict(message: "folder changed; sync again")) {
            try await store.deleteFolder(folder)
        }
        try await store.deleteFolder(renamed)
        let afterDelete = try #require(store.itemVersion(for: "active"))
        let afterTrash = try #require(store.itemVersion(for: "trashed"))
        gate.open()
        _ = try await oldSync.value
        #expect(store.itemVersion(for: "active") == afterDelete)
        #expect(store.itemVersion(for: "trashed") == afterTrash)
        #expect(store.folders == [other])
        #expect(store.search(query: "RenamedFolder", includeDeleted: true).isEmpty)
        #expect(store.items.count == 3)
        #expect(store.deletedItems.count == 1)
        #expect(store.deletedItems.first?.folderId == nil)
        #expect(store.items.first(where: { $0.id == "first" })?.folderId == other.id)
        #expect(store.items.filter { $0.folderId == nil }.count == 2)
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func folderDeletionCannotCrossLockAndUnlock() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let folder = try await store.createFolder(name: "Keep")
        let gate = OneShotGate()
        defer { gate.open() }
        engine.folderWriteGate = gate
        let write = Task { try await store.deleteFolder(folder) }
        try await gate.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword(engine.expectedMasterPassword)
        gate.open()
        await #expect(throws: FfiError.VaultLocked) {
            try await write.value
        }
        #expect(store.folders == [folder])
        #expect(engine.storedFolders == [folder])
    }

    @Test(arguments: [false, true])
    @MainActor
    func folderWriteRejectsReplacementAccountMetadata(duringSnapshot: Bool) async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let engine = MockVaultEngine()
        let backend = MockKeychainBackend()
        let store = makeStore(engine: engine, keychainBackend: backend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "folder@example.com",
            masterPassword: engine.expectedMasterPassword
        )
        let folder = try await store.createFolder(name: "Keep")
        let keychain = KeychainStore(service: "io.damao.realcoffee.test", backend: backend)
        let replacement = KeychainAccountMetadata(baseUrl: "https://other.example", email: "peer@example.com", deviceId: "other")
        if duringSnapshot {
            let gate = OneShotGate()
            defer { gate.open() }
            engine.holdNextListFolders(at: gate)
            let write = Task { try await store.renameFolder(folder, name: "Changed") }
            try await gate.waitUntilEntered()
            try keychain.saveAccountMetadata(replacement)
            gate.open()
            await #expect(throws: FfiError.SignedOut) {
                _ = try await write.value
            }
            #expect(engine.storedFolders.first?.name == "Changed")
        } else {
            try keychain.saveAccountMetadata(replacement)
            await #expect(throws: FfiError.SignedOut) {
                _ = try await store.createFolder(name: "Wrong")
            }
            await #expect(throws: FfiError.SignedOut) {
                try await store.deleteFolder(folder)
            }
            #expect(engine.storedFolders == [folder])
        }
        #expect(store.folders == [folder])
    }

    @Test(arguments: [false, true])
    @MainActor
    func folderRemovalRetiresEveryAffectedActionAndOnlyKeepsProvenApprovals(recovering: Bool) async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        let folder = try await store.createFolder(name: "Group")
        let affected = ["active", "last", "trashed"]
        for index in engine.storedItems.indices where affected.contains(engine.storedItems[index].id) {
            engine.storedItems[index].folderId = folder.id
            engine.storedItems[index].reprompt = 1
        }
        var opaque = MockVaultEngine.sshItem("opaque")
        opaque.folderId = folder.id
        opaque.reprompt = 1
        engine.storedItems.append(opaque)
        try store.reloadItemsFromSharedStorage()
        let oldApproval = try #require(store.repromptVersion(for: opaque.id))
        let first = try #require(store.itemVersion(for: "first"))
        let oldTrash = try #require(store.publishedItem(for: "trashed"))
        let generation = try #require(store.confirmedTrashGeneration(for: oldTrash))
        let previous = try affected.map { id in
            let action = try #require(store.itemVersion(for: id))
            let approval = try #require(store.repromptVersion(for: id))
            return (id, action, approval)
        }
        if recovering {
            let failure = FfiError.Storage(message: "Synthetic folder read failure")
            engine.failNextListFolders(with: failure)
            await #expect(throws: failure) { try await store.deleteFolder(folder) }
            #expect(store.confirmedTrashGeneration(for: oldTrash) == generation)
            let replacement = try await store.createFolder(name: "Next")
            #expect(store.folders == [replacement])
        } else {
            try await store.deleteFolder(folder)
            #expect(store.folders.isEmpty)
        }
        for (id, action, approval) in previous {
            let item = try #require(store.publishedItem(for: id))
            let current = try #require(store.itemVersion(matching: item))
            #expect(item.folderId == nil)
            #expect(current != action)
            #expect(store.repromptVersion(for: id) == approval)
        }
        let newTrash = try #require(store.publishedItem(for: "trashed"))
        let updated = try #require(store.confirmedTrashGeneration(for: newTrash))
        let newApproval = try #require(store.repromptVersion(for: opaque.id))
        #expect(newApproval != oldApproval)
        #expect(updated != generation)
        #expect(store.confirmedTrashGeneration(for: oldTrash) == nil)
        #expect(store.itemVersion(for: "first") == first)
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func folderRenameRequiresAnIsolatedWriteToReuseOpaqueApproval() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        let folder = try await store.createFolder(name: "Group")
        var opaque = MockVaultEngine.sshItem("opaque")
        opaque.reprompt = 1
        engine.storedItems.append(opaque)
        engine.storedItems[0].reprompt = 1
        engine.storedItems[0].notes = "é"
        try store.reloadItemsFromSharedStorage()
        let first = try #require(store.itemVersion(for: "first"))
        let approval = try #require(store.repromptVersion(for: opaque.id))
        let renamed = try await store.renameFolder(folder, name: "Second")
        #expect(store.itemVersion(for: "first") == first)
        #expect(store.repromptVersion(for: opaque.id) == approval)
        engine.storedItems[0].notes = "e\u{301}"
        _ = try await store.renameFolder(renamed, name: "Third")
        let changed = try #require(store.itemVersion(for: "first"))
        let refreshed = try #require(store.repromptVersion(for: opaque.id))
        #expect(changed != first)
        #expect(refreshed != approval)
    }

    @Test
    @MainActor
    func replacingTheSessionBlocksFolderChangesBeforeTheEngineRuns() async throws {
        let directory = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = makeTestPasteboard()
        defer { releaseTestPasteboard(board) }
        let (store, engine) = try await makeTrashFixture(pasteboard: board, tempDir: directory)
        let folder = try await store.createFolder(name: "Original")
        let gate = OneShotGate()
        defer { gate.open() }
        engine.signInGate = gate
        let replacement = Task {
            try await store.signIn(
                baseUrl: "https://vault.example",
                email: "next@example.com",
                masterPassword: engine.expectedMasterPassword
            )
        }
        try await gate.waitUntilEntered()
        #expect(!store.canChangeFolders)
        await #expect(throws: FfiError.VaultLocked) { _ = try await store.createFolder(name: "Wrong") }
        await #expect(throws: FfiError.VaultLocked) { _ = try await store.renameFolder(folder, name: "Wrong") }
        await #expect(throws: FfiError.VaultLocked) { try await store.deleteFolder(folder) }
        #expect(engine.storedFolders == [folder])
        gate.open()
        _ = try await replacement.value
    }

    @Test
    @MainActor
    func itemGenerationsSurviveReorderingAndTrackOnlyChangedRows() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let first = try #require(store.itemGeneration(for: "first"))
        let active = try #require(store.itemGeneration(for: "active"))
        let trashed = try #require(store.itemGeneration(for: "trashed"))
        _ = try await store.sync()
        #expect(store.itemGeneration(for: "active") == active)
        engine.storedItems.reverse()
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemGeneration(for: "first") == first)
        #expect(store.itemGeneration(for: "active") == active)
        #expect(store.itemGeneration(for: "trashed") == trashed)

        let index = try #require(engine.storedItems.firstIndex { $0.id == "active" })
        engine.storedItems[index].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        let changed = try #require(store.itemGeneration(for: "active"))
        #expect(changed != active)
        #expect(store.itemGeneration(for: "first") == first)
        #expect(store.itemGeneration(for: "trashed") == trashed)

        try await store.lock()
        #expect(store.itemGeneration(for: "active") == nil)
        #expect(store.itemGeneration(for: "trashed") == nil)
        try await store.unlockWithPassword(engine.expectedMasterPassword)
        let unlocked = try #require(store.itemGeneration(for: "active"))
        #expect(unlocked != changed)
        try await store.signOut()
        #expect(store.itemGeneration(for: "active") == nil)
    }

    @Test
    @MainActor
    func optimisticMovesInvalidateOnlyTheMovingItemBeforeTheEngineAnswers() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let active = try #require(store.itemGeneration(for: "active"))
        let first = try #require(store.itemGeneration(for: "first"))

        let trashGate = OneShotGate()
        defer { trashGate.open() }
        engine.softDeleteGate = trashGate
        let move = Task { try await store.softDeleteItem(id: "active") }
        try await trashGate.waitUntilEntered()
        let moving = try #require(store.itemGeneration(for: "active"))
        #expect(moving != active)
        #expect(store.itemGeneration(for: "first") == first)
        trashGate.open()
        try await move.value

        let trashed = try #require(store.itemGeneration(for: "active"))
        let restoreGate = OneShotGate()
        defer { restoreGate.open() }
        engine.restoreGate = restoreGate
        let restore = Task { try await store.restoreItem(id: "active") }
        try await restoreGate.waitUntilEntered()
        let restoring = try #require(store.itemGeneration(for: "active"))
        #expect(restoring != trashed)
        #expect(restoring != active)
        #expect(store.itemGeneration(for: "first") == first)
        restoreGate.open()
        _ = try await restore.value
        #expect(store.itemGeneration(for: "first") == first)
    }

    @Test(arguments: [false, true])
    @MainActor
    func trashEligibilityNotifiesOnSettlementWithoutRevivingOldRequests(fails: Bool) async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let index = try #require(engine.storedItems.firstIndex { $0.id == "trashed" })
        engine.storedItems[index].deletedDate = "2026-12-05T01:00:00Z"
        try store.reloadItemsFromSharedStorage()
        let target = try #require(store.deletedItems.first)
        let original = try #require(store.confirmedTrashGeneration(for: target))
        let failure = FfiError.Network(message: "synthetic failure")
        let gate = OneShotGate()
        defer { gate.open() }
        engine.softDeleteGate = gate
        engine.softDeleteFailure = fails ? failure : nil
        let retry = Task { try await store.softDeleteItem(id: target.id) }
        try await gate.waitUntilEntered()
        let (signal, changed) = AsyncStream<Bool>.makeStream()
        let held = withObservationTracking {
            store.confirmedTrashGeneration(for: target)
        } onChange: {
            changed.yield(true)
        }
        #expect(held == nil)
        gate.open()
        if fails {
            await #expect(throws: failure) { try await retry.value }
        } else {
            try await retry.value
        }
        changed.finish()
        var iterator = signal.makeAsyncIterator()
        let notified = await iterator.next()
        #expect(notified == true)
        let restored = try #require(store.confirmedTrashGeneration(for: target))
        #expect(restored != original)
        #expect(engine.trashMoveCalls == ["softDelete:trashed"])
    }

    @Test
    @MainActor
    func duplicateIDsHaveNoGenerationUntilUniquenessIsRestored() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let item = try #require(engine.storedItems.first)
        let original = try #require(store.itemGeneration(for: item.id))
        var duplicate = item
        duplicate.deletedDate = "2026-12-01T00:00:00Z"
        engine.storedItems.append(duplicate)
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemGeneration(for: item.id) == nil)
        engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemGeneration(for: item.id) == nil)
        engine.storedItems.removeLast(2)
        try store.reloadItemsFromSharedStorage()
        let restored = try #require(store.itemGeneration(for: item.id))
        #expect(restored != original)
    }

    @Test
    @MainActor
    func itemGenerationsDistinguishExactIDNameNotesAndPasswordBytes() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let composed = "\u{e9}"
        let decomposed = "e\u{301}"
        var item = makeLoginItem(id: composed, name: composed, username: nil, password: composed)
        item.notes = composed
        engine.storedItems = [item]
        try store.reloadItemsFromSharedStorage()
        let original = try #require(store.itemGeneration(for: composed))
        #expect(store.itemGeneration(for: decomposed) == nil)

        engine.storedItems[0].name = decomposed
        try store.reloadItemsFromSharedStorage()
        let renamed = try #require(store.itemGeneration(for: composed))
        #expect(renamed != original)
        engine.storedItems[0].notes = decomposed
        try store.reloadItemsFromSharedStorage()
        let edited = try #require(store.itemGeneration(for: composed))
        #expect(edited != renamed)
        engine.storedItems[0].login?.password = decomposed
        try store.reloadItemsFromSharedStorage()
        let changed = try #require(store.itemGeneration(for: composed))
        #expect(changed != edited)
        engine.storedItems[0].id = decomposed
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemGeneration(for: composed) == nil)
        let replaced = try #require(store.itemGeneration(for: decomposed))
        #expect(replaced != changed)
    }

    @Test
    @MainActor
    func protectedContentAndUIVersionsAdvanceIndependently() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        var item = makeLoginItem(id: "target", name: "Login", username: nil, password: "sample")
        item.reprompt = 1
        item.fields = [FfiVaultField(name: "Key", fieldType: .hidden, value: "é", linkedId: nil)]
        engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        let action = try #require(store.itemVersion(for: item.id))
        let approval = try #require(store.repromptVersion(for: item.id))
        engine.storedItems.reverse()
        engine.storedItems[1].favorite.toggle()
        try store.reloadItemsFromSharedStorage()
        _ = try await store.sync()
        #expect(store.itemVersion(for: item.id) == action)
        #expect(store.repromptVersion(for: item.id) == approval)

        engine.storedItems[0].favorite.toggle()
        engine.storedItems[0].revisionDate = "2026-12-27T00:00:01Z"
        try store.reloadItemsFromSharedStorage()
        let favorited = try #require(store.itemVersion(for: item.id))
        #expect(favorited != action)
        #expect(store.repromptVersion(for: item.id) == approval)
        engine.storedItems[0].folderId = "work"
        try store.reloadItemsFromSharedStorage()
        let moved = try #require(store.itemVersion(for: item.id))
        #expect(moved != favorited)
        #expect(store.repromptVersion(for: item.id) == approval)
        engine.storedItems[0].fields[0].value = "e\u{301}"
        try store.reloadItemsFromSharedStorage()
        let replaced = try #require(store.itemVersion(for: item.id))
        let changed = try #require(store.repromptVersion(for: item.id))
        #expect(replaced != moved)
        #expect(changed != approval)
        engine.storedItems[0] = item
        try store.reloadItemsFromSharedStorage()
        let restored = try #require(store.repromptVersion(for: item.id))
        #expect(restored != approval)
        #expect(restored != changed)

        engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemVersion(for: item.id) == nil)
        #expect(store.repromptVersion(for: item.id) == nil)
        engine.storedItems.removeLast()
        try store.reloadItemsFromSharedStorage()
        let unique = try #require(store.repromptVersion(for: item.id))
        #expect(unique != restored)
        engine.storedItems.removeFirst()
        try store.reloadItemsFromSharedStorage()
        #expect(store.repromptVersion(for: item.id) == nil)
        engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        let recreated = try #require(store.repromptVersion(for: item.id))
        #expect(recreated != unique)
    }

    @Test
    @MainActor
    func aReorderKeepsVersionsAndNestedByteChangesExpireOnlyTheirRow() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let field = FfiVaultField(name: "Custom", fieldType: .hidden, value: "é", linkedId: nil)
        engine.storedItems[0].fields = [field]
        try store.reloadItemsFromSharedStorage()
        let row = try #require(store.publishedItem(for: "first"))
        let target = try #require(store.itemVersion(for: row.id))
        let active = try #require(store.itemVersion(for: "active"))
        let trash = try #require(store.itemVersion(for: "trashed"))
        engine.storedItems.reverse()
        try store.reloadItemsFromSharedStorage()
        #expect(store.itemVersion(for: row.id) == target)
        #expect(store.publishedItem(for: row.id)?.id == row.id)
        #expect(store.publishedItem(for: "trashed")?.id == "trashed")
        let index = try #require(engine.storedItems.firstIndex { $0.id == row.id })
        engine.storedItems[index].fields[0].value = "e\u{301}"
        try store.reloadItemsFromSharedStorage()
        let updated = try #require(store.itemVersion(for: row.id))
        #expect(updated != target)
        let rejected = store.itemVersion(matching: row) == nil
        #expect(rejected)
        #expect(store.itemVersion(for: "active") == active)
        #expect(store.itemVersion(for: "trashed") == trash)
    }

    @Test
    @MainActor
    func anOpaqueRefreshDoesNotReuseApprovalEvenAtAnEqualRevision() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        var ssh = makeLoginItem(id: "opaque", name: "Key", username: nil, password: nil)
        ssh.login = nil
        ssh.cipherType = .sshKey
        ssh.reprompt = 1
        engine.storedItems.append(ssh)
        try store.reloadItemsFromSharedStorage()
        let first = try #require(store.repromptVersion(for: ssh.id))
        let gate = OneShotGate()
        defer { gate.open() }
        engine.softDeleteGate = gate
        let move = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        #expect(store.repromptVersion(for: ssh.id) == first)
        gate.open()
        try await move.value
        #expect(store.repromptVersion(for: ssh.id) == first)
        _ = try await store.createFolder(name: "New")
        #expect(store.repromptVersion(for: ssh.id) == first)
        _ = try await store.updateItem(ssh)
        let written = try #require(store.repromptVersion(for: ssh.id))
        #expect(written != first)
        engine.peerWriteDuringRead = true
        _ = try await store.createFolder(name: "Another")
        let concurrent = try #require(store.repromptVersion(for: ssh.id))
        #expect(concurrent != written)
        engine.peerWriteDuringRead = false
        engine.peerVersion = nil
        _ = try await store.createFolder(name: "Last")
        let missing = try #require(store.repromptVersion(for: ssh.id))
        #expect(missing != concurrent)
        let index = try #require(engine.storedItems.firstIndex { $0.id == ssh.id })
        engine.storedItems[index].revisionDate = "2026-12-27T00:00:01Z"
        try store.reloadItemsFromSharedStorage()
        let revision = try #require(store.repromptVersion(for: ssh.id))
        try store.reloadItemsFromSharedStorage()
        let reloaded = try #require(store.repromptVersion(for: ssh.id))
        #expect(reloaded != revision)
    }

    @Test
    @MainActor
    func secureNoteCrudLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )

        let folder = try await store.createFolder(name: "Cloud")
        #expect(store.folders.map(\.name) == ["Cloud"])

        let createdNote = try await store.createItem(
            NewFfiVaultItem(
                organizationId: nil,
                folderId: folder.id,
                cipherType: .secureNote,
                name: "OpenAI",
                notes: "Production token",
                favorite: true,
                reprompt: nil,
                fields: [
                    FfiVaultField(name: "token", fieldType: .hidden, value: "sk-proj-1234567890abcdef", linkedId: nil),
                    FfiVaultField(name: "org", fieldType: .text, value: "org-123", linkedId: nil),
                ],
                login: nil,
                secureNote: FfiVaultSecureNote(noteType: 0),
                card: nil,
                identity: nil
            )
        )
        #expect(createdNote.cipherType == .secureNote)
        #expect(store.items.count == 1)

        var updatedItem = createdNote
        updatedItem.name = "OpenAI Prod"
        _ = try await store.updateItem(updatedItem)
        #expect(store.items.first?.name == "OpenAI Prod")

        try await store.softDeleteItem(id: createdNote.id)
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.count == 1)

        _ = try await store.restoreItem(id: createdNote.id)
        #expect(store.items.count == 1)
        #expect(store.deletedItems.isEmpty)

        try await store.deleteItem(id: createdNote.id)
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)

        let summary = try await store.sync()
        #expect(summary.folders == 1)
        #expect(store.lastSyncAt != nil)
        #expect(!store.syncInProgress)
    }

    @Test
    @MainActor
    func bootstrapReopensLockedVaultAndUnlocksWithBiometrics() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let keychain = KeychainStore(service: "io.damao.realcoffee.test", backend: keychainBackend)
        let engine = MockVaultEngine()
        engine.currentStatus = .locked
        engine.storedLastSyncAtMs = 1_765_000_000_000
        engine.storedProfile = FfiVaultProfile(
            id: "user-1",
            name: "Alice",
            email: "alice@example.com",
            emailVerified: true,
            premium: false,
            masterPasswordHint: nil,
            culture: nil,
            twoFactorEnabled: false,
            securityStamp: nil,
            kdf: nil
        )
        engine.storedItems = [
            makeLoginItem(id: "1", name: "GitHub", username: "octocat", password: "pw"),
        ]

        try keychain.saveAccountMetadata(
            KeychainAccountMetadata(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                deviceId: "device-1"
            )
        )
        try keychain.saveUserKey(engine.storedUserKey)
        defaults.set("1:0", forKey: "realcoffee.biometricKeyPolicySignature")
        try keychain.saveSessionTokens(
            FfiSessionTokens(
                accessToken: "token-1",
                tokenType: "Bearer",
                refreshToken: "refresh-1",
                twoFactorToken: nil
            )
        )

        let biometrics = MockBiometricAuthenticator(available: true, nextResult: .success(()))
        biometrics.attach(to: keychainBackend)
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(pasteboard: pasteboard),
            userDefaults: defaults,
            engineFactory: { _, _, _, _ in engine }
        )

        try await store.bootstrap()
        #expect(store.status == .locked)
        #expect(store.email == "alice@example.com")
        #expect(store.baseUrl == "https://vault.example")
        #expect(store.profile?.email == "alice@example.com")
        #expect(store.lastSyncAt != nil)
        #expect(store.items.isEmpty)
        #expect(store.canUnlockWithBiometrics)
        #expect(engine.attachSessionCalls.count == 1)

        try await store.unlockWithBiometrics()
        #expect(store.status == .unlocked)
        #expect(store.items.count == 1)
    }

    @Test
    @MainActor
    func preferencesAndFrecencyPersistAcrossInstances() {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(service: "io.damao.realcoffee.test", backend: MockKeychainBackend())

        let store1 = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: MockBiometricAuthenticator(),
            clipboardService: ClipboardService(pasteboard: pasteboard),
            userDefaults: defaults
        )
        store1.autoCopyTotp = false
        store1.idleAutoLockTimeoutSeconds = 120
        store1.clipboardClearTimeoutSeconds = 45
        store1.isBiometricUnlockEnabled = false
        store1.allowDevicePasscodeFallback = false
        store1.recordUsage(for: "item-1", at: Date(timeIntervalSince1970: 1_765_000_000))

        let store2 = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: MockBiometricAuthenticator(),
            clipboardService: ClipboardService(pasteboard: pasteboard),
            userDefaults: defaults
        )
        #expect(!store2.autoCopyTotp)
        #expect(store2.idleAutoLockTimeoutSeconds == 120)
        #expect(store2.clipboardClearTimeoutSeconds == 45)
        #expect(store2.clipboardService.clearTimeoutSeconds == 45)
        #expect(!store2.isBiometricUnlockEnabled)
        #expect(!store2.allowDevicePasscodeFallback)
        #expect(store2.frecency["item-1"]?.useCount == 1)
    }

    @Test
    @MainActor
    func realFfiEngineSignedOutBoundary() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-ffi-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.test",
            storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
        )
        let keychain = KeychainStore(service: "io.damao.realcoffee.test", backend: MockKeychainBackend())
        try keychain.saveAccountMetadata(
            KeychainAccountMetadata(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                deviceId: "device-1"
            )
        )

        let store = VaultStore(
            environment: environment,
            keychainStore: keychain,
            biometricAuthenticator: MockBiometricAuthenticator(),
            clipboardService: ClipboardService(pasteboard: pasteboard)
        )

        try await store.bootstrap()
        #expect(store.status == .signedOut)
        #expect(FileManager.default.fileExists(atPath: environment.storagePaths.databaseURL.path))
        await #expect(throws: FfiError.SignedOut) {
            try await store.unlockWithBiometrics()
        }
    }

    private func makeStoreTempDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-store-\(UUID().uuidString)", isDirectory: true)
    }

    private var userKeyQuery: KeychainLookupQuery {
        KeychainLookupQuery(
            service: "io.damao.realcoffee.test",
            account: KeychainStore.userKeyAccount,
            accessGroup: nil
        )
    }

    @Test
    @MainActor
    func signInSavesUserKeyWithAccessControlMatchingPasscodeFallback() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )

        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSetOrDevicePasscode
        )

        store.allowDevicePasscodeFallback = false
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
    }

    @Test
    @MainActor
    func userKeySaveFailureDoesNotBlockPasswordUnlock() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()
        try keychainBackend.delete(userKeyQuery)

        keychainBackend.saveError = KeychainStoreError.osStatus(errSecParam)
        try await store.unlockWithPassword("MasterPassword!2026")
        #expect(store.status == .unlocked)
        #expect(!store.hasBiometricKeyStored)
    }

    @Test
    @MainActor
    func turningBiometricUnlockOffDeletesUserKeyAndOnRestoresItWhileUnlocked() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        #expect(store.hasBiometricKeyStored)
        let writesBefore = keychainBackend.writeHistory.count

        store.isBiometricUnlockEnabled = false
        #expect(!store.hasBiometricKeyStored)
        await store.settleBiometricKeyOperations()
        #expect(keychainBackend.deleteHistory.contains(userKeyQuery))
        #expect(!(try keychainBackend.exists(userKeyQuery)))

        store.isBiometricUnlockEnabled = true
        for _ in 0..<200 where !store.hasBiometricKeyStored {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(store.hasBiometricKeyStored)
        #expect(keychainBackend.writeHistory.count == writesBefore + 1)
        #expect(try keychainBackend.exists(userKeyQuery))

        try await store.lock()
        store.isBiometricUnlockEnabled = false
        store.isBiometricUnlockEnabled = true
        #expect(!store.hasBiometricKeyStored)
        await store.settleBiometricKeyOperations()
        #expect(!(try keychainBackend.exists(userKeyQuery)))
    }

    @Test
    @MainActor
    func changingPasscodeFallbackWhileLockedDropsKeyBoundToOldPolicy() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()

        store.allowDevicePasscodeFallback = false
        #expect(!store.hasBiometricKeyStored)
        await store.settleBiometricKeyOperations()
        await #expect(throws: VaultStoreError.missingBiometricKey) {
            try await store.unlockWithBiometrics()
        }
    }

    @MainActor
    private func seedKeySavedWithPasscodeFallback(
        engine: MockVaultEngine,
        keychainBackend: MockKeychainBackend,
        defaults: UserDefaults,
        pasteboard: TestPasteboard,
        tempDir: URL,
        lockAfterSignIn: Bool
    ) async throws {
        let oldStore = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        oldStore.allowDevicePasscodeFallback = true
        _ = try await oldStore.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        if lockAfterSignIn {
            try await oldStore.lock()
        }
        await oldStore.settleBiometricKeyOperations()
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSetOrDevicePasscode
        )
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:1")
    }

    @Test
    @MainActor
    func freshStoreSavesUserKeyBiometryOnly() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        #expect(!store.allowDevicePasscodeFallback)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await store.settleBiometricKeyOperations()

        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")
    }

    @Test
    @MainActor
    func bootstrapResavesUnlockedKeyFromOldPasscodeDefaultBiometryOnly() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        try await seedKeySavedWithPasscodeFallback(
            engine: engine,
            keychainBackend: keychainBackend,
            defaults: defaults,
            pasteboard: pasteboard,
            tempDir: tempDir,
            lockAfterSignIn: false
        )
        defaults.removeObject(forKey: "realcoffee.allowDevicePasscodeFallback")

        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await store.bootstrap()
        await store.settleBiometricKeyOperations()

        #expect(store.status == .unlocked)
        #expect(!store.allowDevicePasscodeFallback)
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(try keychainBackend.exists(userKeyQuery))
        #expect(store.hasBiometricKeyStored)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")
    }

    @Test
    @MainActor
    func bootstrapDeletesLockedKeyFromOldPasscodeDefaultAndPasswordUnlockResavesBiometryOnly() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        try await seedKeySavedWithPasscodeFallback(
            engine: engine,
            keychainBackend: keychainBackend,
            defaults: defaults,
            pasteboard: pasteboard,
            tempDir: tempDir,
            lockAfterSignIn: true
        )
        defaults.removeObject(forKey: "realcoffee.allowDevicePasscodeFallback")

        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await store.bootstrap()
        await store.settleBiometricKeyOperations()

        #expect(store.status == .locked)
        #expect(!(try keychainBackend.exists(userKeyQuery)))
        #expect(!store.hasBiometricKeyStored)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == nil)
        await #expect(throws: VaultStoreError.missingBiometricKey) {
            try await store.unlockWithBiometrics()
        }

        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleBiometricKeyOperations()
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")
    }

    @Test
    @MainActor
    func bootstrapDeletesLockedKeyWithoutRecordedPolicyAndPasswordUnlockResavesBiometryOnly() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        try await seedKeySavedWithPasscodeFallback(
            engine: engine,
            keychainBackend: keychainBackend,
            defaults: defaults,
            pasteboard: pasteboard,
            tempDir: tempDir,
            lockAfterSignIn: true
        )
        defaults.removeObject(forKey: "realcoffee.allowDevicePasscodeFallback")
        defaults.removeObject(forKey: "realcoffee.biometricKeyPolicySignature")

        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await store.bootstrap()
        await store.settleBiometricKeyOperations()

        #expect(store.status == .locked)
        #expect(!(try keychainBackend.exists(userKeyQuery)))
        #expect(!store.hasBiometricKeyStored)
        #expect(!store.canUnlockWithBiometrics)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == nil)
        await #expect(throws: VaultStoreError.missingBiometricKey) {
            try await store.unlockWithBiometrics()
        }

        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleBiometricKeyOperations()
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(store.hasBiometricKeyStored)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")

        try await store.lock()
        await store.settleBiometricKeyOperations()
        let writesBefore = keychainBackend.writeHistory.count
        let nextStore = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await nextStore.bootstrap()
        await nextStore.settleBiometricKeyOperations()

        #expect(nextStore.status == .locked)
        #expect(keychainBackend.writeHistory.count == writesBefore)
        #expect(try keychainBackend.exists(userKeyQuery))
        #expect(nextStore.canUnlockWithBiometrics)
    }

    @Test
    @MainActor
    func bootstrapResavesUnlockedKeyWithoutRecordedPolicyBiometryOnlyOnce() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        try await seedKeySavedWithPasscodeFallback(
            engine: engine,
            keychainBackend: keychainBackend,
            defaults: defaults,
            pasteboard: pasteboard,
            tempDir: tempDir,
            lockAfterSignIn: false
        )
        defaults.removeObject(forKey: "realcoffee.allowDevicePasscodeFallback")
        defaults.removeObject(forKey: "realcoffee.biometricKeyPolicySignature")

        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await store.bootstrap()
        await store.settleBiometricKeyOperations()

        #expect(store.status == .unlocked)
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(try keychainBackend.exists(userKeyQuery))
        #expect(store.hasBiometricKeyStored)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")
        let writesBefore = keychainBackend.writeHistory.count

        let nextStore = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await nextStore.bootstrap()
        await nextStore.settleBiometricKeyOperations()

        #expect(keychainBackend.writeHistory.count == writesBefore)
        #expect(try keychainBackend.exists(userKeyQuery))
        #expect(nextStore.hasBiometricKeyStored)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:0")
    }

    @Test
    @MainActor
    func explicitStoredPasscodeFallbackKeepsKeyAcrossBootstrap() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let engine = MockVaultEngine()
        let keychainBackend = MockKeychainBackend()
        try await seedKeySavedWithPasscodeFallback(
            engine: engine,
            keychainBackend: keychainBackend,
            defaults: defaults,
            pasteboard: pasteboard,
            tempDir: tempDir,
            lockAfterSignIn: true
        )
        let writesBefore = keychainBackend.writeHistory.count

        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        try await store.bootstrap()
        await store.settleBiometricKeyOperations()

        #expect(store.allowDevicePasscodeFallback)
        #expect(store.hasBiometricKeyStored)
        #expect(try keychainBackend.exists(userKeyQuery))
        #expect(keychainBackend.writeHistory.count == writesBefore)
        #expect(defaults.string(forKey: "realcoffee.biometricKeyPolicySignature") == "1:1")

        try await store.unlockWithPassword("MasterPassword!2026")
        await store.settleBiometricKeyOperations()
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSetOrDevicePasscode
        )
    }

    @Test
    @MainActor
    func fallbackToggledOffOnOffLeavesKeyOnStrictestPolicy() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { gate.enter($0) }

        store.allowDevicePasscodeFallback = false
        store.allowDevicePasscodeFallback = true
        store.allowDevicePasscodeFallback = false

        gate.release { $0.accessControl == .biometryCurrentSet }
        for _ in 0..<500 where gate.enteredCount < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        gate.releaseAll()
        await store.settleBiometricKeyOperations()

        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(store.hasBiometricKeyStored)
    }

    @Test
    @MainActor
    func staleStoreSavesWithPersistedStricterPasscodePolicy() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        defaults.set(true, forKey: "realcoffee.biometricUnlockEnabled")
        defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
        let keychainBackend = MockKeychainBackend()
        let extensionStore = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        #expect(extensionStore.allowDevicePasscodeFallback)
        defaults.set(false, forKey: "realcoffee.allowDevicePasscodeFallback")

        _ = try await extensionStore.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await extensionStore.settleBiometricKeyOperations()

        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
    }

    @Test
    @MainActor
    func staleStoreDoesNotSaveKeyAfterBiometricsWereDisabledElsewhere() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        defaults.set(true, forKey: "realcoffee.biometricUnlockEnabled")
        let keychainBackend = MockKeychainBackend()
        let extensionStore = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        #expect(extensionStore.isBiometricUnlockEnabled)
        defaults.set(false, forKey: "realcoffee.biometricUnlockEnabled")

        _ = try await extensionStore.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await extensionStore.settleBiometricKeyOperations()

        #expect(keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount) == nil)
        #expect(!(try keychainBackend.exists(userKeyQuery)))
    }

    @Test
    @MainActor
    func lateSaveFromStaleStoreCannotRestorePasscodeFallbackAfterStricterRewrite() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        defaults.set(true, forKey: "realcoffee.biometricUnlockEnabled")
        defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
        let keychainBackend = MockKeychainBackend()
        let storeA = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        let staleStore = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        _ = try await storeA.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await storeA.settleBiometricKeyOperations()
        #expect(staleStore.allowDevicePasscodeFallback)

        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { request in
            if request.account == KeychainStore.userKeyAccount,
               request.accessControl == .biometryCurrentSetOrDevicePasscode {
                gate.enter(request)
            }
        }
        let externalLock = try ExternalLockHolder(directory: tempDir)
        let staleSignIn = Task { @MainActor in
            _ = try await staleStore.signIn(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                masterPassword: "MasterPassword!2026"
            )
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        storeA.allowDevicePasscodeFallback = false
        try await Task.sleep(nanoseconds: 100_000_000)
        externalLock.release()
        gate.releaseAll()
        try await staleSignIn.value
        await staleStore.settleBiometricKeyOperations()
        await storeA.settleBiometricKeyOperations()

        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
        #expect(try keychainBackend.exists(userKeyQuery))
    }

    @Test
    @MainActor
    func lateSaveFromStaleStoreDeletesKeyWhenBiometricsWereDisabledElsewhere() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        defaults.set(true, forKey: "realcoffee.biometricUnlockEnabled")
        defaults.set(true, forKey: "realcoffee.allowDevicePasscodeFallback")
        let keychainBackend = MockKeychainBackend()
        let storeA = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        let staleStore = makeStore(
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir,
            userDefaults: defaults
        )
        _ = try await storeA.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await storeA.settleBiometricKeyOperations()
        #expect(staleStore.isBiometricUnlockEnabled)

        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { request in
            if request.account == KeychainStore.userKeyAccount {
                gate.enter(request)
            }
        }
        let externalLock = try ExternalLockHolder(directory: tempDir)
        let staleSignIn = Task { @MainActor in
            _ = try await staleStore.signIn(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                masterPassword: "MasterPassword!2026"
            )
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        storeA.isBiometricUnlockEnabled = false
        try await Task.sleep(nanoseconds: 100_000_000)
        externalLock.release()
        gate.releaseAll()
        try await staleSignIn.value
        await staleStore.settleBiometricKeyOperations()
        await storeA.settleBiometricKeyOperations()

        #expect(!(try keychainBackend.exists(userKeyQuery)))
    }

    @Test
    @MainActor
    func stricterPolicySaveFailingAfterLockRemovesPasscodeEnabledKey() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        store.allowDevicePasscodeFallback = true
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        await store.settleBiometricKeyOperations()
        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { gate.enter($0) }

        store.isBiometricUnlockEnabled = false
        store.isBiometricUnlockEnabled = true
        for _ in 0..<500 where gate.enteredCount < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        store.allowDevicePasscodeFallback = false
        try await store.lock()
        gate.releaseAll()
        await store.settleBiometricKeyOperations()
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(!(try keychainBackend.exists(userKeyQuery)))
        #expect(!store.hasBiometricKeyStored)
    }

    @Test
    @MainActor
    func disablingBiometricsThenLockingWithSaveInFlightLeavesNoKey() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        store.isBiometricUnlockEnabled = false
        await store.settleBiometricKeyOperations()
        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { gate.enter($0) }

        store.isBiometricUnlockEnabled = true
        for _ in 0..<500 where gate.enteredCount < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        store.isBiometricUnlockEnabled = false
        try await store.lock()
        gate.releaseAll()
        await store.settleBiometricKeyOperations()
        try await Task.sleep(nanoseconds: 50_000_000)

        #expect(!(try keychainBackend.exists(userKeyQuery)))
        #expect(!store.hasBiometricKeyStored)
    }

    @Test
    @MainActor
    func passwordUnlockSaveRacingWithBiometricsToggleOffLeavesNoKey() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let store = makeStore(keychainBackend: keychainBackend, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()
        let gate = ControlledSaveGate()
        keychainBackend.saveGate = { gate.enter($0) }

        let unlock = Task { @MainActor in
            try await store.unlockWithPassword("MasterPassword!2026")
        }
        for _ in 0..<500 where gate.enteredCount < 1 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        store.isBiometricUnlockEnabled = false
        gate.releaseAll()
        try await unlock.value
        await store.settleBiometricKeyOperations()

        #expect(store.status == .unlocked)
        #expect(!(try keychainBackend.exists(userKeyQuery)))
        #expect(!store.hasBiometricKeyStored)
    }

    @Test
    @MainActor
    func bootstrapRemovesLegacyUnprotectedUserKey() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let keychain = KeychainStore(service: "io.damao.realcoffee.test", backend: keychainBackend)
        let engine = MockVaultEngine()
        engine.currentStatus = .locked
        engine.storedProfile = FfiVaultProfile(
            id: "user-1",
            name: "Alice",
            email: "alice@example.com",
            emailVerified: true,
            premium: false,
            masterPasswordHint: nil,
            culture: nil,
            twoFactorEnabled: false,
            securityStamp: nil,
            kdf: nil
        )
        try keychain.saveAccountMetadata(
            KeychainAccountMetadata(
                baseUrl: "https://vault.example",
                email: "alice@example.com",
                deviceId: "device-1"
            )
        )
        keychainBackend.seedLegacyUnprotectedItem(
            KeychainWriteRequest(
                service: "io.damao.realcoffee.test",
                account: KeychainStore.userKeyAccount,
                accessGroup: nil,
                accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String,
                data: engine.storedUserKey
            )
        )

        let biometrics = MockBiometricAuthenticator()
        biometrics.attach(to: keychainBackend)
        let store = VaultStore(
            environment: AppEnvironment(
                keychainService: "io.damao.realcoffee.test",
                storagePaths: StoragePaths(baseDirectory: tempDir, source: .custom)
            ),
            keychainStore: keychain,
            biometricAuthenticator: biometrics,
            clipboardService: ClipboardService(pasteboard: pasteboard),
            engineFactory: { _, _, _, _ in engine }
        )

        try await store.bootstrap()
        #expect(store.status == .locked)
        #expect(!store.hasBiometricKeyStored)
        #expect(!store.canUnlockWithBiometrics)
        #expect(!(try keychain.hasUserKey()))

        try await store.unlockWithPassword("MasterPassword!2026")
        #expect(store.hasBiometricKeyStored)
        #expect(
            keychainBackend.lastWrite(forAccount: KeychainStore.userKeyAccount)?.accessControl
                == .biometryCurrentSet
        )
    }

    @Test
    @MainActor
    func invalidatedBiometricKeyRequiresMasterPasswordThenIsResaved() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let engine = MockVaultEngine()
        let store = makeStore(
            engine: engine,
            keychainBackend: keychainBackend,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()

        keychainBackend.invalidatedOnRead = true
        await #expect(throws: VaultStoreError.missingBiometricKey) {
            try await store.unlockWithBiometrics()
        }
        #expect(store.status == .locked)
        #expect(!store.hasBiometricKeyStored)
        #expect(engine.unlockWithUserKeyCalls.isEmpty)

        keychainBackend.invalidatedOnRead = false
        try await store.unlockWithPassword("MasterPassword!2026")
        #expect(store.hasBiometricKeyStored)
        try await store.lock()
        try await store.unlockWithBiometrics()
        #expect(store.status == .unlocked)
    }

    @Test
    @MainActor
    func biometricUnlockMapsKeychainErrorsAndNeverEvaluatesPolicy() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }

        let keychainBackend = MockKeychainBackend()
        let biometrics = MockBiometricAuthenticator()
        let store = makeStore(
            keychainBackend: keychainBackend,
            biometrics: biometrics,
            pasteboard: pasteboard,
            tempDir: tempDir
        )
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try await store.lock()

        keychainBackend.authenticatedLoadError = KeychainStoreError.osStatus(errSecUserCanceled)
        await #expect(throws: BiometricAuthError.cancelled) {
            try await store.unlockWithBiometrics(reason: "caller supplied reason")
        }
        keychainBackend.authenticatedLoadError = KeychainStoreError.osStatus(errSecAuthFailed)
        await #expect(throws: BiometricAuthError.failed("Biometric authentication failed.")) {
            try await store.unlockWithBiometrics()
        }
        #expect(store.hasBiometricKeyStored)
        #expect(store.status == .locked)
        #expect(biometrics.authenticateCallCount == 0)
        #expect(Set(keychainBackend.authenticatedLoadReasons) == [KeychainStore.userKeyUnlockReason])
    }

    @MainActor
    private func makeTrashFixture(
        pasteboard: TestPasteboard,
        tempDir: URL
    ) async throws -> (store: VaultStore, engine: MockVaultEngine) {
        let engine = MockVaultEngine()
        var trashed = makeLoginItem(id: "trashed", name: "Old", username: "old", password: "old-password")
        trashed.deletedDate = "2026-12-01T00:00:00Z"
        engine.storedItems = [
            makeLoginItem(id: "first", name: "First", username: "one", password: "first-password"),
            makeLoginItem(id: "active", name: "Active", username: "two", password: "active-password"),
            makeLoginItem(id: "last", name: "Last", username: "three", password: "last-password"),
            trashed,
        ]
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        return (store, engine)
    }

    @MainActor
    private func expectStoreMatchesEngine(_ store: VaultStore, _ engine: MockVaultEngine) throws {
        let engineItems = try engine.listAllItems()
        #expect(store.items == engineItems.filter { $0.deletedDate == nil })
        #expect(store.deletedItems == engineItems.filter { $0.deletedDate != nil })
    }

    @Test
    @MainActor
    func trashMovesApplyBeforeTheEngineAnswers() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let softDeleteGate = OneShotGate()
        engine.softDeleteGate = softDeleteGate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await softDeleteGate.waitUntilEntered()
        #expect(!store.items.contains { $0.id == "active" })
        #expect(store.deletedItems.contains { $0.id == "active" && $0.deletedDate != nil })
        softDeleteGate.open()
        try await softDelete.value
        try expectStoreMatchesEngine(store, engine)

        let restoreGate = OneShotGate()
        engine.restoreGate = restoreGate
        let restore = Task { try await store.restoreItem(id: "trashed") }
        try await restoreGate.waitUntilEntered()
        #expect(store.items.contains { $0.id == "trashed" && $0.deletedDate == nil })
        #expect(!store.deletedItems.contains { $0.id == "trashed" })
        restoreGate.open()
        _ = try await restore.value
        try expectStoreMatchesEngine(store, engine)

        let deleteGate = OneShotGate()
        engine.deleteGate = deleteGate
        let delete = Task { try await store.deleteItem(id: "active") }
        try await deleteGate.waitUntilEntered()
        #expect(!store.items.contains { $0.id == "active" })
        #expect(!store.deletedItems.contains { $0.id == "active" })
        deleteGate.open()
        try await delete.value
        try expectStoreMatchesEngine(store, engine)
        #expect(!(try engine.listAllItems()).contains { $0.id == "active" })
    }

    @Test
    @MainActor
    func failedTrashMovesPutTheItemBackAndRethrow() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let failure = FfiError.Network(message: "server unreachable")
        engine.trashMoveFailure = failure
        let originalItems = store.items
        let originalDeletedItems = store.deletedItems

        let softDeleteGate = OneShotGate()
        engine.softDeleteGate = softDeleteGate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await softDeleteGate.waitUntilEntered()
        #expect(!store.items.contains { $0.id == "active" })
        softDeleteGate.open()
        await #expect(throws: failure) { try await softDelete.value }
        #expect(store.items == originalItems)
        #expect(store.deletedItems == originalDeletedItems)

        let restoreGate = OneShotGate()
        engine.restoreGate = restoreGate
        let restore = Task { try await store.restoreItem(id: "trashed") }
        try await restoreGate.waitUntilEntered()
        #expect(!store.deletedItems.contains { $0.id == "trashed" })
        restoreGate.open()
        await #expect(throws: failure) { _ = try await restore.value }
        #expect(store.items == originalItems)
        #expect(store.deletedItems == originalDeletedItems)

        let deleteGate = OneShotGate()
        engine.deleteGate = deleteGate
        let delete = Task { try await store.deleteItem(id: "trashed") }
        try await deleteGate.waitUntilEntered()
        #expect(!store.deletedItems.contains { $0.id == "trashed" })
        deleteGate.open()
        await #expect(throws: failure) { try await delete.value }
        #expect(store.items == originalItems)
        #expect(store.deletedItems == originalDeletedItems)
    }

    @Test
    @MainActor
    func syncDuringHeldSoftDeleteKeepsTheItemInTrash() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        try await store.sync()
        #expect(engine.syncCallCount == 1)
        #expect(!store.items.contains { $0.id == "active" })
        #expect(store.deletedItems.filter { $0.id == "active" }.count == 1)

        gate.open()
        try await softDelete.value
        try expectStoreMatchesEngine(store, engine)
        #expect(store.deletedItems.first { $0.id == "active" }?.deletedDate == "2026-12-05T01:00:00Z")
    }

    @Test
    @MainActor
    func otherMutationsAndSharedReloadsDuringHeldSoftDeleteKeepTheItemInTrash() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()

        let created = try await store.createItem(
            NewFfiVaultItem(
                organizationId: nil,
                folderId: nil,
                cipherType: .secureNote,
                name: "Note",
                notes: "body",
                favorite: false,
                reprompt: nil,
                fields: [],
                login: nil,
                secureNote: FfiVaultSecureNote(noteType: 0),
                card: nil,
                identity: nil
            )
        )
        #expect(store.items.contains { $0.id == created.id })
        #expect(!store.items.contains { $0.id == "active" })
        #expect(store.deletedItems.filter { $0.id == "active" }.count == 1)

        try store.reloadItemsFromSharedStorage()
        #expect(!store.items.contains { $0.id == "active" })
        #expect(store.deletedItems.filter { $0.id == "active" }.count == 1)

        gate.open()
        try await softDelete.value
        try expectStoreMatchesEngine(store, engine)
    }

    @MainActor
    private func settle(until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    @Test(arguments: [false, true])
    @MainActor
    func restoreStartedDuringHeldSoftDeleteWinsInEitherReleaseOrder(releaseLaterFirst: Bool) async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let softDeleteGate = OneShotGate()
        let restoreGate = OneShotGate()
        engine.softDeleteGate = softDeleteGate
        engine.restoreGate = restoreGate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await softDeleteGate.waitUntilEntered()
        let restore = Task { try await store.restoreItem(id: "active") }
        try await settle { store.items.contains { $0.id == "active" } }
        #expect(store.items.filter { $0.id == "active" }.count == 1)
        #expect(!store.deletedItems.contains { $0.id == "active" })

        if releaseLaterFirst {
            restoreGate.open()
            try await settle { engine.trashMoveCalls.count == 2 && store.deletedItems.contains { $0.id == "active" } }
            #expect(store.items.filter { $0.id == "active" }.count == 1)
            softDeleteGate.open()
        } else {
            softDeleteGate.open()
            try await softDelete.value
            #expect(store.items.filter { $0.id == "active" }.count == 1)
            #expect(!store.deletedItems.contains { $0.id == "active" })
            restoreGate.open()
        }
        try await softDelete.value
        _ = try await restore.value

        #expect(engine.trashMoveCalls == ["softDelete:active", "restore:active"])
        try expectStoreMatchesEngine(store, engine)
        #expect(store.items.filter { $0.id == "active" }.count == 1)
    }

    @Test
    @MainActor
    func deleteStartedDuringHeldRestoreRunsAfterItAndRemovesTheItem() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let restoreGate = OneShotGate()
        let deleteGate = OneShotGate()
        engine.restoreGate = restoreGate
        engine.deleteGate = deleteGate
        let restore = Task { try await store.restoreItem(id: "trashed") }
        try await restoreGate.waitUntilEntered()
        let delete = Task { try await store.deleteItem(id: "trashed") }
        try await settle { !store.items.contains { $0.id == "trashed" } }
        #expect(!store.items.contains { $0.id == "trashed" })
        #expect(!store.deletedItems.contains { $0.id == "trashed" })

        deleteGate.open()
        try await settle { engine.trashMoveCalls.count == 2 && store.items.contains { $0.id == "trashed" } }
        #expect(!store.items.contains { $0.id == "trashed" })
        #expect(!store.deletedItems.contains { $0.id == "trashed" })
        restoreGate.open()
        _ = try await restore.value
        try await delete.value

        #expect(engine.trashMoveCalls == ["restore:trashed", "delete:trashed"])
        try expectStoreMatchesEngine(store, engine)
        #expect(!store.items.contains { $0.id == "trashed" })
        #expect(!store.deletedItems.contains { $0.id == "trashed" })
    }

    @Test
    @MainActor
    func failedSoftDeleteKeepsTheQueuedDeleteAndRethrows() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let failure = FfiError.Network(message: "server unreachable")
        engine.softDeleteFailure = failure

        let softDeleteGate = OneShotGate()
        let deleteGate = OneShotGate()
        engine.softDeleteGate = softDeleteGate
        engine.deleteGate = deleteGate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await softDeleteGate.waitUntilEntered()
        let delete = Task { try await store.deleteItem(id: "active") }
        try await settle { !store.deletedItems.contains { $0.id == "active" } }
        #expect(!store.items.contains { $0.id == "active" })
        #expect(!store.deletedItems.contains { $0.id == "active" })

        deleteGate.open()
        try await settle { engine.trashMoveCalls.contains("delete:active") }
        softDeleteGate.open()
        await #expect(throws: failure) { try await softDelete.value }
        #expect(!store.items.contains { $0.id == "active" })
        #expect(!store.deletedItems.contains { $0.id == "active" })
        try await delete.value

        #expect(engine.trashMoveCalls == ["softDelete:active", "delete:active"])
        try expectStoreMatchesEngine(store, engine)
        #expect(!store.items.contains { $0.id == "active" })
        #expect(!store.deletedItems.contains { $0.id == "active" })
    }

    @Test
    @MainActor
    func movesOfDifferentItemsReachTheEngineTogether() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let first = Task { try await store.softDeleteItem(id: "active") }
        let second = Task { try await store.softDeleteItem(id: "first") }
        try await gate.waitUntilEntered(count: 2)
        gate.open()
        try await first.value
        try await second.value
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func movesOfDifferentItemsSettleWhenTheSecondEngineCallAnswersFirst() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let firstCall = OneShotGate()
        engine.softDeleteGates["active"] = firstCall
        let first = Task { try await store.softDeleteItem(id: "active") }
        try await firstCall.waitUntilEntered()

        let secondAnswer = OneShotGate()
        engine.holdNextListFolders(at: secondAnswer)
        let second = Task { try await store.softDeleteItem(id: "first") }
        try await secondAnswer.waitUntilEntered()

        firstCall.open()
        try await first.value

        secondAnswer.open()
        try await second.value
        #expect(engine.trashMoveCalls == ["softDelete:first", "softDelete:active"])
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func syncReadBeforeAMoveDoesNotUndoTheMoveWhenItAnswersLast() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let syncAnswer = OneShotGate()
        engine.holdNextListFolders(at: syncAnswer)
        let sync = Task { try await store.sync() }
        try await syncAnswer.waitUntilEntered()

        try await store.softDeleteItem(id: "active")
        syncAnswer.open()
        _ = try await sync.value
        #expect(store.deletedItems.contains { $0.id == "active" })
        #expect(store.watchtowerReport == RealCoffeeCore.analyzeVault(store.items))
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func itemOnlyReloadDuringASyncKeepsTheFoldersTheSyncRead() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)
        let serverFolder = FfiVaultFolder(
            id: "folder-server",
            name: "From Server",
            creationDate: "2026-12-05T00:00:00Z",
            revisionDate: "2026-12-05T00:00:00Z"
        )
        engine.storedFolders.append(serverFolder)
        #expect(!store.folders.contains(serverFolder))

        let syncAnswer = OneShotGate()
        engine.holdNextListFolders(at: syncAnswer)
        let sync = Task { try await store.sync() }
        try await syncAnswer.waitUntilEntered()

        try store.reloadItemsFromSharedStorage()
        syncAnswer.open()
        _ = try await sync.value
        #expect(store.folders.contains(serverFolder))
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func lockWhileAMoveIsQueuedDropsItWithoutReachingTheEngine() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        let restore = Task { try await store.restoreItem(id: "active") }
        try await settle { store.items.contains { $0.id == "active" } }
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")

        gate.open()
        await #expect(throws: FfiError.VaultLocked) { try await softDelete.value }
        await #expect(throws: FfiError.VaultLocked) { _ = try await restore.value }
        #expect(engine.trashMoveCalls == ["softDelete:active"])
        try expectStoreMatchesEngine(store, engine)
        #expect(store.items.filter { $0.id == "active" }.count == 1)
    }

    @Test
    @MainActor
    func lockDuringHeldSoftDeleteDropsThePendingMove() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        try await store.lock()
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)

        gate.open()
        await #expect(throws: FfiError.VaultLocked) { try await softDelete.value }
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)

        try await store.unlockWithPassword("MasterPassword!2026")
        try expectStoreMatchesEngine(store, engine)
        #expect(store.items.contains { $0.id == "active" })
    }

    @Test
    @MainActor
    func unlockBeforeHeldSoftDeleteAnswersShowsOnlyTheEngineState() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        try await store.lock()
        try await store.unlockWithPassword("MasterPassword!2026")
        try expectStoreMatchesEngine(store, engine)

        gate.open()
        await #expect(throws: FfiError.VaultLocked) { try await softDelete.value }
        try expectStoreMatchesEngine(store, engine)
        #expect(store.items.filter { $0.id == "active" }.count == 1)

        try await store.sync()
        try expectStoreMatchesEngine(store, engine)
    }

    @Test
    @MainActor
    func signOutDuringHeldSoftDeleteDropsThePendingMove() async throws {
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let (store, engine) = try await makeTrashFixture(pasteboard: pasteboard, tempDir: tempDir)

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "active") }
        try await gate.waitUntilEntered()
        let seededItems = engine.storedItems
        try await store.signOut()
        #expect(store.items.isEmpty)
        #expect(store.deletedItems.isEmpty)

        engine.storedItems = seededItems
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        try expectStoreMatchesEngine(store, engine)

        gate.open()
        await #expect(throws: FfiError.VaultLocked) { try await softDelete.value }
        try expectStoreMatchesEngine(store, engine)
        #expect(store.items.filter { $0.id == "active" }.count == 1)
    }
    @Test
    @MainActor
    func passkeyCleanupDuringHeldSoftDeleteWritesTheEngineCopy() async throws {
        let suiteName = "io.damao.realcoffee.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = makeStoreTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let pasteboard = makeTestPasteboard()
        defer { releaseTestPasteboard(pasteboard) }
        let engine = MockVaultEngine()
        let store = makeStore(engine: engine, pasteboard: pasteboard, tempDir: tempDir, userDefaults: defaults)
        _ = try await store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let userHandle = Data("user-1".utf8)
        let ticket = store.beginPasskeyRegistration(userHandle: userHandle, attachesToExistingItem: true)
        PasskeyRegistrationLedger(defaults: defaults).markAbandoned(fingerprint: ticket.fingerprint, credentialIdRaw: nil)
        var owner = makeLoginItem(id: "owner", name: "example.com", username: "alice", password: "owner-password")
        owner.login?.fido2Credentials = [
            FfiVaultFido2Credential(
                credentialId: nil,
                keyType: "public-key",
                keyAlgorithm: "ECDSA",
                keyCurve: "P-256",
                keyValue: "dGVzdC1rZXk",
                rpId: "example.com",
                userHandle: AutoFillCredentialMapper.encodeBase64Url(userHandle),
                userName: "alice",
                counter: "0",
                rpName: "example.com",
                userDisplayName: nil,
                discoverable: "true",
                creationDate: ticket.creationDate
            ),
        ]
        engine.storedItems = [owner]
        try store.reloadItemsFromSharedStorage()

        let gate = OneShotGate()
        engine.softDeleteGate = gate
        let softDelete = Task { try await store.softDeleteItem(id: "owner") }
        try await gate.waitUntilEntered()
        try await store.sync()

        let stored = try engine.getItem(id: "owner")
        #expect(stored.deletedDate == nil)
        #expect(stored.login?.fido2Credentials.isEmpty == true)
        #expect(PasskeyRegistrationLedger(defaults: defaults).records.isEmpty)
        #expect(!store.items.contains { $0.id == "owner" })

        gate.open()
        try await softDelete.value
        try expectStoreMatchesEngine(store, engine)
    }
}

private final class ExternalLockHolder {
    private let descriptor: Int32

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("userkey.lock").path
        descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0, flock(descriptor, LOCK_EX) == 0 else {
            throw POSIXError(.EIO)
        }
    }

    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
