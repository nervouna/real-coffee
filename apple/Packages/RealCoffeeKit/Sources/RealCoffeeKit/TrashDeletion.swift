import Foundation
import Observation

final class TrashAuthorization: FfiTrashAuthorization, Sendable {
    let engine: any FfiVaultEngineProtocol
    let engineEpoch: UInt64
    let epoch: UInt64
    private let generation: SessionGeneration
    private let account: KeychainAccountMetadata
    private let keychain: KeychainStore
    private let lock: UserKeyMutationLock
    private let tokens: FfiSessionTokens

    init?(
        engine: any FfiVaultEngineProtocol, generation: SessionGeneration,
        account: KeychainAccountMetadata, keychain: KeychainStore, lock: UserKeyMutationLock
    ) {
        guard let engineEpoch = try? engine.sessionEpoch(),
              let tokens = try? engine.exportSessionForKeystore() else { return nil }
        self.engine = engine
        self.engineEpoch = engineEpoch
        self.generation = generation
        epoch = generation.current
        self.account = account
        self.keychain = keychain
        self.lock = lock
        self.tokens = tokens
    }

    func isCurrent() -> Bool {
        do {
            return try lock.withLock {
                try generation.require(epoch)
                guard try keychain.loadAccountMetadata() == account,
                      try keychain.loadSessionTokens() == tokens else { return false }
                return generation.current == epoch
            }
        } catch {
            return false
        }
    }

    func matchesSession() -> Bool {
        isCurrent() && (try? engine.sessionEpoch()) == engineEpoch
            && (try? engine.exportSessionForKeystore()) == tokens
    }

    func storageWitness() throws -> ItemReadWitness {
        guard matchesSession(), let before = ItemReadWitness(engine: engine) else {
            throw FfiError.SignedOut
        }
        _ = try engine.trashedItemIds(expectedEpoch: engineEpoch)
        guard before == ItemReadWitness(engine: engine), matchesSession() else {
            throw FfiError.SignedOut
        }
        return before
    }
}

@MainActor
@Observable
public final class TrashDeletion {
    public struct Target: Equatable, Sendable {
        public let version: VaultStore.ItemVersion
        let revisionDate: String
        let deletedDate: String
        let lockMark: UInt64

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.version == rhs.version && lhs.lockMark == rhs.lockMark
                && lhs.revisionDate.utf8.elementsEqual(rhs.revisionDate.utf8)
                && lhs.deletedDate.utf8.elementsEqual(rhs.deletedDate.utf8)
        }
    }

    let cancellation = FfiTrashCancellation()
    public let total: Int
    public private(set) var deleted = 0
    public private(set) var skipped = 0
    public private(set) var failed = 0
    public private(set) var unknown = 0
    public private(set) var isStopping = false
    public private(set) var isRefreshing = false
    public private(set) var refreshFailed = false
    public private(set) var isFinished = false

    init(total: Int) {
        self.total = total
    }

    public var processed: Int { deleted + skipped + failed + unknown }
    public var unprocessed: Int { total - processed }

    public func stop() {
        guard !isFinished, !isRefreshing, !isStopping else { return }
        cancellation.cancel()
        isStopping = true
    }

    func record(_ outcome: FfiTrashOutcome) {
        switch outcome {
        case .deleted:
            deleted += 1
        case .skipped:
            skipped += 1
        case .failed:
            failed += 1
        case .unknown:
            unknown += 1
            stop()
        case .unauthorized:
            failed += 1
            stop()
        case .stopped:
            stop()
        }
    }

    func beginRefresh() {
        isStopping = false
        isRefreshing = true
    }

    func finish(refreshed: Bool) {
        refreshFailed = !refreshed
        isRefreshing = false
        isFinished = true
    }
}
