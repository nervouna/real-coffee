import Foundation
import Testing
@testable import RealCoffee

@Suite
struct ExtensionFolderTests {
    private struct Sandbox {
        let root: URL
        let bundled: URL
        let target: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("realcoffee-extfolder-\(UUID().uuidString)", isDirectory: true)
            bundled = root.appendingPathComponent("bundle/ChromeExtension", isDirectory: true)
            target = root.appendingPathComponent("support/RealCoffee/ChromeExtension", isDirectory: true)
            try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
        }

        var folder: ExtensionFolder {
            ExtensionFolder(bundled: bundled, target: target)
        }

        var parent: URL {
            target.deletingLastPathComponent()
        }

        func writeBundle(_ files: [String: String]) throws {
            try FileManager.default.removeItem(at: bundled)
            try FileManager.default.createDirectory(at: bundled, withIntermediateDirectories: true)
            for (name, text) in files {
                let url = bundled.appendingPathComponent(name)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try Data(text.utf8).write(to: url)
            }
        }

        func targetFiles() throws -> [String: String] {
            try Self.read(target)
        }

        static func read(_ unresolvedRoot: URL) throws -> [String: String] {
            let root = unresolvedRoot.resolvingSymlinksInPath()
            let rootCount = root.pathComponents.count
            var result: [String: String] = [:]
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
                return result
            }
            for case let url as URL in enumerator {
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                    continue
                }
                result[url.resolvingSymlinksInPath().pathComponents.dropFirst(rootCount).joined(separator: "/")] = try String(contentsOf: url, encoding: .utf8)
            }
            return result
        }

        func stagingEntries() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [])
                .filter { $0.hasPrefix(ExtensionFolder.stagingPrefix) }
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private static let bundleA = ["manifest.json": "{\"v\":1}", "js/app.js": "one"]
    private static let bundleB = ["manifest.json": "{\"v\":2}", "js/app.js": "two", "js/extra.js": "more"]

    @Test
    func onlyCanonicalNonTestBuildsWrite() {
        #expect(ExtensionFolderPolicy.shouldWrite(bundleIdentifier: "io.damao.realcoffee", isXCTestHost: false))
        #expect(!ExtensionFolderPolicy.shouldWrite(bundleIdentifier: "io.damao.realcoffee", isXCTestHost: true))
        #expect(!ExtensionFolderPolicy.shouldWrite(bundleIdentifier: "io.damao.realcoffee.dev", isXCTestHost: false))
        #expect(!ExtensionFolderPolicy.shouldWrite(bundleIdentifier: nil, isXCTestHost: false))
        for identifier in ["", "io.damao.realcoffee.tests", "IO.DAMAO.REALCOFFEE", "io.damao.realcoffee "] {
            #expect(!ExtensionFolderPolicy.shouldWrite(bundleIdentifier: identifier, isXCTestHost: false))
        }
    }

    @Test
    func hostedTestProcessNeverWrites() {
        #expect(!ExtensionFolderPolicy.shouldWriteForCurrentProcess())
    }

    @Test
    func launchRefreshDeclinedByPolicyLeavesTargetUntouched() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)

        ExtensionFolder.refreshAtLaunch(shouldWrite: false, folder: sandbox.folder)

        #expect(!FileManager.default.fileExists(atPath: sandbox.parent.path))
    }

    @Test
    func launchRefreshAllowedByPolicyWrites() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)

        ExtensionFolder.refreshAtLaunch(shouldWrite: true, folder: sandbox.folder)

        #expect(try sandbox.targetFiles() == Self.bundleA)
    }

    @Test
    func missingFolderIsCreated() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)

        #expect(try sandbox.folder.refresh() == .created)
        #expect(try sandbox.targetFiles() == Self.bundleA)
        #expect(sandbox.stagingEntries().isEmpty)
    }

    @Test
    func changedBundleReplacesFolderIncludingRemovedFiles() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleB)
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(Self.bundleA)

        #expect(try sandbox.folder.refresh() == .replaced)
        #expect(try sandbox.targetFiles() == Self.bundleA)
        #expect(sandbox.stagingEntries().count == 1)
    }

    @Test
    func swappedOutFolderSurvivesUntilTheNextRefresh() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(Self.bundleB)
        _ = try sandbox.folder.refresh()
        let swappedOut = try #require(sandbox.stagingEntries().first)
        #expect(try Sandbox.read(sandbox.parent.appendingPathComponent(swappedOut)) == Self.bundleA)

        try sandbox.writeBundle(Self.bundleA)
        #expect(try sandbox.folder.refresh() == .replaced)
        #expect(sandbox.stagingEntries().count == 1)
        #expect(sandbox.stagingEntries().first != swappedOut)

        #expect(try sandbox.folder.refresh() == .unchanged)
        #expect(sandbox.stagingEntries().isEmpty)
    }

    @Test
    func sameSizeDifferentBytesCountsAsChanged() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(["manifest.json": "{}", "a.js": "aaaa"])
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(["manifest.json": "{}", "a.js": "bbbb"])

        #expect(try sandbox.folder.refresh() == .replaced)
        #expect(try sandbox.targetFiles()["a.js"] == "bbbb")
    }

    @Test
    func extraFileInTargetCountsAsChanged() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try Data("x".utf8).write(to: sandbox.target.appendingPathComponent("stray.js"))

        #expect(try sandbox.folder.refresh() == .replaced)
        #expect(try sandbox.targetFiles() == Self.bundleA)
    }

    @Test
    func unchangedBundleWritesNothing() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        let before = try FileManager.default.attributesOfItem(atPath: sandbox.target.path)[.systemFileNumber] as? Int
        let manifestBefore = try FileManager.default
            .attributesOfItem(atPath: sandbox.target.appendingPathComponent("manifest.json").path)[.modificationDate] as? Date

        #expect(try sandbox.folder.refresh() == .unchanged)

        let after = try FileManager.default.attributesOfItem(atPath: sandbox.target.path)[.systemFileNumber] as? Int
        let manifestAfter = try FileManager.default
            .attributesOfItem(atPath: sandbox.target.appendingPathComponent("manifest.json").path)[.modificationDate] as? Date
        #expect(before == after)
        #expect(manifestBefore == manifestAfter)
        #expect(sandbox.stagingEntries().isEmpty)
    }

    @Test
    func refreshStoppedBeforeTheSwapLeavesTheOldCopyWholeAndNextLaunchCleansUp() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(Self.bundleB)

        let staging = try sandbox.folder.stage()

        #expect(try sandbox.targetFiles() == Self.bundleA)
        #expect(try Sandbox.read(staging) == Self.bundleB)
        #expect(sandbox.stagingEntries().count == 1)

        #expect(try sandbox.folder.refresh() == .replaced)
        #expect(try sandbox.targetFiles() == Self.bundleB)
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(sandbox.stagingEntries().count == 1)
    }

    @Test
    func refreshStoppedBeforeTheFirstSwapLeavesNoTarget() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)

        _ = try sandbox.folder.stage()

        #expect(!FileManager.default.fileExists(atPath: sandbox.target.path))
    }

    @Test
    func failedSwapKeepsTheFolderAndRemovesStaging() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(Self.bundleB)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: sandbox.parent.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sandbox.parent.path) }

        #expect(throws: (any Error).self) {
            try sandbox.folder.refresh()
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sandbox.parent.path)
        #expect(try sandbox.targetFiles() == Self.bundleA)
        #expect(sandbox.stagingEntries().isEmpty)
    }

    @Test
    func bundleWithoutManifestLeavesTheFolderAlone() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try sandbox.writeBundle(["js/app.js": "orphan"])

        #expect(throws: ExtensionFolderError.bundleIncomplete) {
            try sandbox.folder.refresh()
        }
        #expect(try sandbox.targetFiles() == Self.bundleA)
    }

    @Test
    func missingBundleLeavesTheFolderAlone() throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        try sandbox.writeBundle(Self.bundleA)
        _ = try sandbox.folder.refresh()
        try FileManager.default.removeItem(at: sandbox.bundled)

        #expect(throws: ExtensionFolderError.bundleMissing) {
            try sandbox.folder.refresh()
        }
        #expect(try sandbox.targetFiles() == Self.bundleA)
    }

    @Test
    func concurrentReaderNeverSeesAPartialExtension() async throws {
        let sandbox = try Sandbox()
        defer { sandbox.cleanUp() }
        let bundleA = Self.bundleA
        let bundleB = Self.bundleB
        let bigA = bundleA.merging((0..<40).map { ("pad/\($0).js", "a\($0)") }) { $1 }
        let bigB = bundleB.merging((0..<40).map { ("pad/\($0).js", "b\($0)") }) { $1 }
        try sandbox.writeBundle(bigA)
        _ = try sandbox.folder.refresh()

        let manifest = sandbox.target.appendingPathComponent("manifest.json")
        let validManifests = [bigA["manifest.json"]!, bigB["manifest.json"]!]
        let reader = Task.detached { () -> (reads: Int, bad: Int) in
            var reads = 0
            var bad = 0
            while !Task.isCancelled {
                reads += 1
                guard let text = try? String(contentsOf: manifest, encoding: .utf8),
                      validManifests.contains(text) else {
                    bad += 1
                    continue
                }
            }
            return (reads, bad)
        }

        for round in 0..<10 {
            try sandbox.writeBundle(round.isMultiple(of: 2) ? bigB : bigA)
            _ = try sandbox.folder.refresh()
        }
        reader.cancel()
        let result = await reader.value

        #expect(result.reads > 0)
        #expect(result.bad == 0)
        #expect(try sandbox.targetFiles() == bigA || sandbox.targetFiles() == bigB)
    }
}
