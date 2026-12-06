import Foundation
import SQLite3
import Testing
@testable import RealCoffeeKit

final class LiveLegacyDatabase {
    private var handle: OpaquePointer?

    init(at url: URL, rows: [String], checkpoint: Bool) throws {
        guard sqlite3_open(url.path, &handle) == SQLITE_OK else {
            throw POSIXError(.EIO)
        }
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA wal_autocheckpoint=0")
        try run("CREATE TABLE items (name TEXT)")
        if checkpoint {
            try run("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        for row in rows {
            try run("INSERT INTO items (name) VALUES ('\(row)')")
        }
    }

    func run(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw POSIXError(.EIO)
        }
    }

    func close() {
        sqlite3_close(handle)
        handle = nil
    }

    deinit {
        sqlite3_close(handle)
    }
}

func readRows(from url: URL) throws -> [String] {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        throw POSIXError(.EIO)
    }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "SELECT name FROM items ORDER BY rowid", -1, &statement, nil) == SQLITE_OK else {
        throw POSIXError(.EIO)
    }
    defer { sqlite3_finalize(statement) }
    var rows: [String] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        rows.append(String(cString: sqlite3_column_text(statement, 0)))
    }
    return rows
}

func writeSQLiteFixture(at url: URL, rows: [String]) throws {
    let database = try LiveLegacyDatabase(at: url, rows: rows, checkpoint: true)
    database.close()
}

@Suite
struct StorageMigrationTests {
    private func makeDirectories() throws -> (root: URL, source: URL, destination: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-migration-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return (root, source, destination)
    }

    private func entries(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0 != ".storage-migration.lock" && $0 != StorageMigration.completionMarkerName }
            .sorted()
    }

    @Test
    func snapshotCarriesUncheckpointedWalContentWhileTheLegacyDatabaseIsOpen() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["one", "two", "three"],
            checkpoint: true
        )
        try legacy.run("INSERT INTO items (name) VALUES ('four')")
        defer { legacy.close() }

        let outcome = try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        #expect(outcome == .migrated(fileCount: 1))
        #expect(try readRows(from: dirs.destination.appendingPathComponent("vault.db")) == ["one", "two", "three", "four"])
        #expect(try entries(in: dirs.destination) == ["vault.db"])
        try SQLiteSnapshot.verifyIntegrity(of: dirs.destination.appendingPathComponent("vault.db"))
    }

    @Test
    func legacyFilesStayAfterMigrationAndAreRemovedOnRequest() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["one"],
            checkpoint: false
        )
        defer { legacy.close() }
        try Data("lock".utf8).write(to: dirs.source.appendingPathComponent("userkey.lock"))

        try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        let before = try entries(in: dirs.source)
        #expect(before.contains("vault.db"))
        #expect(before.contains("vault.db-wal"))

        StorageMigration().removeLegacyStores(in: [dirs.source])

        #expect(try entries(in: dirs.source) == ["userkey.lock"])
    }

    @Test
    func runsOnlyOnce() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["one"],
            checkpoint: true
        )
        defer { legacy.close() }

        let migration = StorageMigration()
        #expect(try migration.migrate(from: dirs.source, to: dirs.destination) == .migrated(fileCount: 1))
        try FileManager.default.removeItem(at: dirs.destination.appendingPathComponent("vault.db"))
        #expect(try migration.migrate(from: dirs.source, to: dirs.destination) == .notNeeded)
        #expect(!FileManager.default.fileExists(atPath: dirs.destination.appendingPathComponent("vault.db").path))
    }

    @Test
    func neverOverwritesAnExistingDestinationStore() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["old"],
            checkpoint: true
        )
        defer { legacy.close() }
        try Data("current".utf8).write(to: dirs.destination.appendingPathComponent("vault.db"))

        let outcome = try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        #expect(outcome == .destinationAlreadyPopulated)
        #expect(try Data(contentsOf: dirs.destination.appendingPathComponent("vault.db")) == Data("current".utf8))
    }

    @Test
    func leavesNoPartialDestinationWhenTheSourceIsNotAValidDatabase() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try Data("not a database, just some bytes".utf8).write(to: dirs.source.appendingPathComponent("vault.db"))

        #expect(throws: EnvironmentConfigurationError.storageMigrationFailed) {
            try StorageMigration().migrate(from: dirs.source, to: dirs.destination)
        }
        #expect(try entries(in: dirs.source) == ["vault.db"])
        #expect(try entries(in: dirs.destination).isEmpty)
    }

    @Test
    func reportsNotNeededWithoutASourceStore() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }

        #expect(try StorageMigration().migrate(from: dirs.source, to: dirs.destination) == .notNeeded)
        #expect(
            try StorageMigration().migrate(
                from: dirs.root.appendingPathComponent("missing", isDirectory: true),
                to: dirs.destination
            ) == .notNeeded
        )
        #expect(try StorageMigration().migrate(from: dirs.source, to: dirs.source) == .notNeeded)
    }

    @Test
    func recoversFromOrphanedSidecarsAndStagingLeftByAnInterruptedRun() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["one"],
            checkpoint: true
        )
        defer { legacy.close() }
        try Data("stale".utf8).write(to: dirs.destination.appendingPathComponent("vault.db-wal"))
        let staging = dirs.destination.appendingPathComponent(".rc-migration-old", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: staging.appendingPathComponent("vault.db"))

        let outcome = try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        #expect(outcome == .migrated(fileCount: 1))
        #expect(try entries(in: dirs.destination) == ["vault.db"])
        #expect(try readRows(from: dirs.destination.appendingPathComponent("vault.db")) == ["one"])
    }

    @Test
    func concurrentMigrationsMoveTheStoreExactlyOnce() async throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let legacy = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["one"],
            checkpoint: true
        )
        defer { legacy.close() }
        let results = ResultsBox()

        try await BlockingWork.run {
            DispatchQueue.concurrentPerform(iterations: 6) { _ in
                let outcome = try? StorageMigration().migrate(from: dirs.source, to: dirs.destination)
                results.append(outcome)
            }
        }

        let outcomes = results.values
        #expect(outcomes.count == 6)
        #expect(!outcomes.contains(where: { $0 == nil }))
        #expect(outcomes.filter { $0 == .migrated(fileCount: 1) }.count == 1)
        #expect(try readRows(from: dirs.destination.appendingPathComponent("vault.db")) == ["one"])
    }

    @Test
    func picksTheFirstSourceThatHoldsAStore() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        let second = dirs.root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let first = try LiveLegacyDatabase(
            at: dirs.source.appendingPathComponent("vault.db"),
            rows: ["first"],
            checkpoint: true
        )
        let other = try LiveLegacyDatabase(at: second.appendingPathComponent("vault.db"), rows: ["second"], checkpoint: true)
        defer {
            first.close()
            other.close()
        }

        _ = try StorageMigration().migrate(fromAny: [dirs.source, second], to: dirs.destination)

        #expect(try readRows(from: dirs.destination.appendingPathComponent("vault.db")) == ["first"])
        #expect(FileManager.default.fileExists(atPath: second.appendingPathComponent("vault.db").path))
    }
}

private final class ResultsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [StorageMigrationOutcome?] = []

    var values: [StorageMigrationOutcome?] { lock.withLock { storage } }

    func append(_ value: StorageMigrationOutcome?) {
        lock.withLock { storage.append(value) }
    }
}

@Suite
struct LegacyStoreSignOutTests {
    @Test
    @MainActor
    func signOutRemovesLegacyDatabaseFilesAndSecondLaunchDoesNotMigrateAgain() async throws {
        let fixture = SharedStoreFixture()
        defer { fixture.tearDown() }
        let legacy = FileManager.default.temporaryDirectory
            .appendingPathComponent("realcoffee-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: legacy) }
        try writeSQLiteFixture(at: legacy.appendingPathComponent("vault.db"), rows: ["one"])
        try FileManager.default.createDirectory(at: fixture.tempDir, withIntermediateDirectories: true)

        #expect(try StorageMigration().migrate(from: legacy, to: fixture.tempDir) == .migrated(fileCount: 1))
        #expect(try StorageMigration().migrate(from: legacy, to: fixture.tempDir) == .notNeeded)
        #expect(FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vault.db").path))

        let store = fixture.makeStore(legacyDirectories: [legacy])
        try await fixture.signIn(store)
        try await store.signOut()

        #expect(!FileManager.default.fileExists(atPath: legacy.appendingPathComponent("vault.db").path))
    }
}
