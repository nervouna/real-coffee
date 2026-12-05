import Foundation
import SQLite3

public enum StorageMigrationOutcome: Sendable, Equatable {
    case notNeeded
    case destinationAlreadyPopulated
    case migrated(fileCount: Int)
}

public struct StorageMigration: Sendable {
    public static let completionMarkerName = ".storage-migration.done"

    public let databaseFilename: String

    public init(databaseFilename: String = AppEnvironment.defaultDatabaseFilename) {
        self.databaseFilename = databaseFilename
    }

    @discardableResult
    public func migrate(from source: URL, to destination: URL) throws -> StorageMigrationOutcome {
        try migrate(fromAny: [source], to: destination)
    }

    @discardableResult
    public func migrate(fromAny sources: [URL], to destination: URL) throws -> StorageMigrationOutcome {
        let fileManager = FileManager.default
        let marker = destination.appendingPathComponent(Self.completionMarkerName, isDirectory: false)
        let candidates = sources.filter { $0.standardizedFileURL != destination.standardizedFileURL }
        guard !fileManager.fileExists(atPath: marker.path),
              firstSourceDatabase(in: candidates, fileManager: fileManager) != nil
        else {
            return .notNeeded
        }

        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let lock = AdvisoryFileLock(
            fileURL: destination.appendingPathComponent(".storage-migration.lock", isDirectory: false)
        )
        return try lock.withLock {
            try migrateLocked(candidates: candidates, to: destination, marker: marker, fileManager: fileManager)
        }
    }

    public func removeLegacyStores(in directories: [URL]) {
        let fileManager = FileManager.default
        for directory in directories {
            guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
                continue
            }
            for entry in entries where entry.lastPathComponent.hasPrefix(databaseFilename) {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    private func firstSourceDatabase(in candidates: [URL], fileManager: FileManager) -> URL? {
        for candidate in candidates {
            let database = candidate.appendingPathComponent(databaseFilename, isDirectory: false)
            if fileManager.fileExists(atPath: database.path) {
                return database
            }
        }
        return nil
    }

    private func migrateLocked(
        candidates: [URL],
        to destination: URL,
        marker: URL,
        fileManager: FileManager
    ) throws -> StorageMigrationOutcome {
        guard !fileManager.fileExists(atPath: marker.path),
              let sourceDatabase = firstSourceDatabase(in: candidates, fileManager: fileManager)
        else {
            return .notNeeded
        }
        let destinationDatabase = destination.appendingPathComponent(databaseFilename, isDirectory: false)
        guard !fileManager.fileExists(atPath: destinationDatabase.path) else {
            try writeMarker(marker)
            return .destinationAlreadyPopulated
        }

        do {
            for orphan in try fileManager.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
            where orphan.lastPathComponent.hasPrefix(databaseFilename)
                || orphan.lastPathComponent.hasPrefix(Self.stagingPrefix) {
                try fileManager.removeItem(at: orphan)
            }
        } catch {
            throw EnvironmentConfigurationError.storageMigrationFailed
        }

        let staging = destination.appendingPathComponent("\(Self.stagingPrefix)\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fileManager.removeItem(at: staging) }

        let snapshot = staging.appendingPathComponent(databaseFilename, isDirectory: false)
        do {
            try SQLiteSnapshot.copy(from: sourceDatabase, to: snapshot)
            try SQLiteSnapshot.verifyIntegrity(of: snapshot)
            try fileManager.moveItem(at: snapshot, to: destinationDatabase)
            try writeMarker(marker)
        } catch {
            try? fileManager.removeItem(at: destinationDatabase)
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
        return .migrated(fileCount: 1)
    }

    private func writeMarker(_ marker: URL) throws {
        try Data().write(to: marker, options: .atomic)
    }

    private static let stagingPrefix = ".rc-migration-"
}

enum SQLiteSnapshot {
    static func copy(from source: URL, to destination: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(source.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 5000)
        let quoted = destination.path.replacingOccurrences(of: "'", with: "''")
        guard sqlite3_exec(database, "VACUUM INTO '\(quoted)'", nil, nil, nil) == SQLITE_OK else {
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
    }

    static func verifyIntegrity(of file: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let database = handle else {
            sqlite3_close(handle)
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "PRAGMA integrity_check", -1, &statement, nil) == SQLITE_OK else {
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
        defer { sqlite3_finalize(statement) }
        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                rows.append(String(cString: text))
            }
        }
        guard rows == ["ok"] else {
            throw EnvironmentConfigurationError.storageMigrationFailed
        }
    }
}

public enum LegacyPreferenceMigration {
    public static let markerKey = "realcoffee.preferencesMigrated"
    public static let keyPrefix = "realcoffee."

    @discardableResult
    public static func migrate(from legacy: [UserDefaults], to destination: UserDefaults) -> Int {
        guard destination.object(forKey: markerKey) == nil else {
            return 0
        }
        var copied = 0
        for source in legacy where source !== destination {
            for (key, value) in source.dictionaryRepresentation()
            where key.hasPrefix(keyPrefix) && destination.object(forKey: key) == nil {
                destination.set(value, forKey: key)
                copied += 1
            }
        }
        destination.set(true, forKey: markerKey)
        return copied
    }
}
