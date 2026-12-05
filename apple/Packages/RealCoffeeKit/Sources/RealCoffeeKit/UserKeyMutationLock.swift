import Foundation

struct AdvisoryFileLock: Sendable {
    let fileURL: URL

    func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let descriptor = open(fileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}

struct UserKeyMutationLock: Sendable {
    static let filename = "userkey.lock"

    let directory: URL

    var lockFileURL: URL {
        directory.appendingPathComponent(Self.filename, isDirectory: false)
    }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        try AdvisoryFileLock(fileURL: lockFileURL).withLock(body)
    }
}

struct ThreadSafeUserDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults?

    init(_ defaults: UserDefaults?) {
        self.defaults = defaults
    }

    func bool(forKey key: String) -> Bool? {
        defaults?.object(forKey: key) as? Bool
    }

    func string(forKey key: String) -> String? {
        defaults?.string(forKey: key)
    }

    func set(_ value: String, forKey key: String) {
        defaults?.set(value, forKey: key)
    }

    func remove(forKey key: String) {
        defaults?.removeObject(forKey: key)
    }
}
