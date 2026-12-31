import Foundation
import Observation

final class TrashAuthorization: FfiTrashAuthorization {
    private let check: @Sendable () -> Bool

    init(_ check: @escaping @Sendable () -> Bool) {
        self.check = check
    }

    func isCurrent() -> Bool {
        check()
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
