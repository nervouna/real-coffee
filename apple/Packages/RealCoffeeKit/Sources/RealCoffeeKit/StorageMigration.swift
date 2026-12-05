import CryptoKit
import Foundation

public enum StorageMigrationOutcome: Sendable, Equatable {
    case notNeeded
    case destinationAlreadyPopulated
    case migrated(fileCount: Int)
}

public struct StorageMigration: Sendable {
    public typealias FileCopier = @Sendable (URL, URL) throws -> Void

    public let databaseFilename: String
    private let copier: FileCopier

    public init(
        databaseFilename: String = AppEnvironment.defaultDatabaseFilename,
        copier: @escaping FileCopier = { source, destination in
            try FileManager.default.copyItem(at: source, to: destination)
        }
    ) {
        self.databaseFilename = databaseFilename
        self.copier = copier
    }

    @discardableResult
    public func migrate(from source: URL, to destination: URL) throws -> StorageMigrationOutcome {
        try migrate(fromAny: [source], to: destination)
    }

    @discardableResult
    public func migrate(fromAny sources: [URL], to destination: URL) throws -> StorageMigrationOutcome {
        let fileManager = FileManager.default
        let candidates = sources.filter { $0.standardizedFileURL != destination.standardizedFileURL }
        guard firstSourceWithStore(in: candidates, fileManager: fileManager) != nil else {
            return .notNeeded
        }

        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        let lock = AdvisoryFileLock(
            fileURL: destination.appendingPathComponent(".storage-migration.lock", isDirectory: false)
        )
        return try lock.withLock {
            try migrateLocked(candidates: candidates, to: destination, fileManager: fileManager)
        }
    }

    private func firstSourceWithStore(in candidates: [URL], fileManager: FileManager) -> (URL, [URL])? {
        for candidate in candidates {
            guard let files = try? storeFiles(in: candidate, fileManager: fileManager),
                  files.contains(where: { $0.lastPathComponent == databaseFilename })
            else {
                continue
            }
            return (candidate, files)
        }
        return nil
    }

    private func migrateLocked(
        candidates: [URL],
        to destination: URL,
        fileManager: FileManager
    ) throws -> StorageMigrationOutcome {
        guard let (_, sourceFiles) = firstSourceWithStore(in: candidates, fileManager: fileManager) else {
            return .notNeeded
        }
        let destinationDatabase = destination.appendingPathComponent(databaseFilename, isDirectory: false)
        guard !fileManager.fileExists(atPath: destinationDatabase.path) else {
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

        let checksums: [String: String]
        do {
            checksums = try stage(sourceFiles, into: staging)
        } catch {
            throw EnvironmentConfigurationError.storageMigrationFailed
        }

        let ordered = sourceFiles.sorted { lhs, rhs in
            (lhs.lastPathComponent == databaseFilename ? 1 : 0) < (rhs.lastPathComponent == databaseFilename ? 1 : 0)
        }
        var placed: [URL] = []
        do {
            for file in ordered {
                let target = destination.appendingPathComponent(file.lastPathComponent, isDirectory: false)
                try fileManager.moveItem(
                    at: staging.appendingPathComponent(file.lastPathComponent, isDirectory: false),
                    to: target
                )
                placed.append(target)
            }
            for target in placed {
                guard try Self.checksum(of: target) == checksums[target.lastPathComponent] else {
                    throw EnvironmentConfigurationError.storageMigrationFailed
                }
            }
        } catch {
            for target in placed {
                try? fileManager.removeItem(at: target)
            }
            throw EnvironmentConfigurationError.storageMigrationFailed
        }

        for file in sourceFiles {
            try? fileManager.removeItem(at: file)
        }
        return .migrated(fileCount: sourceFiles.count)
    }

    private static let stagingPrefix = ".rc-migration-"

    private func storeFiles(in directory: URL, fileManager: FileManager) throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else {
            return []
        }
        return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(databaseFilename) }
    }

    private func stage(_ files: [URL], into staging: URL) throws -> [String: String] {
        var checksums: [String: String] = [:]
        for file in files {
            let copy = staging.appendingPathComponent(file.lastPathComponent, isDirectory: false)
            try copier(file, copy)
            let sourceChecksum = try Self.checksum(of: file)
            guard try Self.checksum(of: copy) == sourceChecksum else {
                throw EnvironmentConfigurationError.storageMigrationFailed
            }
            checksums[file.lastPathComponent] = sourceChecksum
        }
        return checksums
    }

    private static func checksum(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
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
