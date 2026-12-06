import Foundation

struct SessionSuperseded: Error {}

final class SessionGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    var current: UInt64 {
        lock.withLock { value }
    }

    func advance() {
        lock.withLock { value &+= 1 }
    }

    func require(_ generation: UInt64) throws {
        guard current == generation else {
            throw SessionSuperseded()
        }
    }
}
