#if os(macOS)
import Foundation

public final class KeyHandoffSecret: @unchecked Sendable {
    private let storage: UnsafeMutableRawBufferPointer
    private let lock = NSLock()

    init(count: Int) {
        storage = .allocate(byteCount: count, alignment: 16)
        storage.initializeMemory(as: UInt8.self, repeating: 0)
    }

    public convenience init(copying bytes: Data) {
        self.init(count: bytes.count)
        bytes.withUnsafeBytes { source in
            storage.copyMemory(from: source)
        }
    }

    deinit {
        wipe()
        storage.deallocate()
    }

    public var count: Int {
        storage.count
    }

    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try lock.withLock {
            try body(UnsafeRawBufferPointer(storage))
        }
    }

    func withUnsafeMutableBytes<R>(_ body: (UnsafeMutableRawBufferPointer) throws -> R) rethrows -> R {
        try lock.withLock {
            try body(storage)
        }
    }

    public func wipe() {
        lock.withLock {
            guard let base = storage.baseAddress, storage.count > 0 else {
                return
            }
            _ = memset_s(base, storage.count, 0, storage.count)
        }
    }

    var isWiped: Bool {
        withUnsafeBytes { bytes in
            bytes.allSatisfy { $0 == 0 }
        }
    }
}
#endif
