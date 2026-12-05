import Foundation
import Testing
@testable import RealCoffeeKit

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
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    @Test
    func movesDatabaseAndSidecarsAndRemovesSourceAfterVerification() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try Data("db".utf8).write(to: dirs.source.appendingPathComponent("vault.db"))
        try Data("wal".utf8).write(to: dirs.source.appendingPathComponent("vault.db-wal"))
        try Data("shm".utf8).write(to: dirs.source.appendingPathComponent("vault.db-shm"))
        try Data("lock".utf8).write(to: dirs.source.appendingPathComponent("userkey.lock"))

        let outcome = try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        #expect(outcome == .migrated(fileCount: 3))
        #expect(try entries(in: dirs.destination) == ["vault.db", "vault.db-shm", "vault.db-wal"])
        #expect(try Data(contentsOf: dirs.destination.appendingPathComponent("vault.db")) == Data("db".utf8))
        #expect(try Data(contentsOf: dirs.destination.appendingPathComponent("vault.db-wal")) == Data("wal".utf8))
        #expect(try entries(in: dirs.source) == ["userkey.lock"])
    }

    @Test
    func runsOnlyOnce() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try Data("db".utf8).write(to: dirs.source.appendingPathComponent("vault.db"))

        let migration = StorageMigration()
        #expect(try migration.migrate(from: dirs.source, to: dirs.destination) == .migrated(fileCount: 1))
        #expect(try migration.migrate(from: dirs.source, to: dirs.destination) == .notNeeded)
        #expect(try Data(contentsOf: dirs.destination.appendingPathComponent("vault.db")) == Data("db".utf8))
    }

    @Test
    func neverOverwritesAnExistingDestinationStore() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try Data("old".utf8).write(to: dirs.source.appendingPathComponent("vault.db"))
        try Data("current".utf8).write(to: dirs.destination.appendingPathComponent("vault.db"))

        let outcome = try StorageMigration().migrate(from: dirs.source, to: dirs.destination)

        #expect(outcome == .destinationAlreadyPopulated)
        #expect(try Data(contentsOf: dirs.destination.appendingPathComponent("vault.db")) == Data("current".utf8))
        #expect(try Data(contentsOf: dirs.source.appendingPathComponent("vault.db")) == Data("old".utf8))
    }

    @Test
    func keepsSourceAndLeavesNoPartialDestinationWhenCopyDoesNotVerify() throws {
        let dirs = try makeDirectories()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try Data("db-contents".utf8).write(to: dirs.source.appendingPathComponent("vault.db"))
        try Data("wal-contents".utf8).write(to: dirs.source.appendingPathComponent("vault.db-wal"))

        let migration = StorageMigration(copier: { _, destination in
            try Data("truncated".utf8).write(to: destination)
        })

        #expect(throws: EnvironmentConfigurationError.storageMigrationFailed) {
            try migration.migrate(from: dirs.source, to: dirs.destination)
        }
        #expect(try entries(in: dirs.source) == ["vault.db", "vault.db-wal"])
        #expect(try Data(contentsOf: dirs.source.appendingPathComponent("vault.db")) == Data("db-contents".utf8))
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
}
