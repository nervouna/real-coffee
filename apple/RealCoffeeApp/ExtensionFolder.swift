import Darwin
import Foundation
import os

enum ExtensionFolderPolicy {
    static func shouldWrite(bundleIdentifier: String?, isXCTestHost: Bool) -> Bool {
        UpdaterStartPolicy.shouldStart(bundleIdentifier: bundleIdentifier, isXCTestHost: isXCTestHost)
    }

    static func shouldWriteForCurrentProcess() -> Bool {
        UpdaterStartPolicy.shouldStartForCurrentProcess()
    }
}

enum ExtensionFolderError: Error, Equatable {
    case bundleMissing
    case bundleIncomplete
    case swapFailed(Int32)
}

struct ExtensionFolder: Sendable {
    enum Outcome: Equatable, Sendable {
        case created
        case replaced
        case unchanged
    }

    static let stagingPrefix = ".ChromeExtension.staging-"

    let bundled: URL
    let target: URL

    static func defaultTarget() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("RealCoffee", isDirectory: true)
            .appendingPathComponent("ChromeExtension", isDirectory: true)
    }

    static func live() -> ExtensionFolder? {
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("ChromeExtension", isDirectory: true),
              let target = defaultTarget() else {
            return nil
        }
        return ExtensionFolder(bundled: bundled, target: target)
    }

    static func refreshAtLaunch(
        shouldWrite: Bool = ExtensionFolderPolicy.shouldWriteForCurrentProcess(),
        folder: ExtensionFolder? = ExtensionFolder.live()
    ) {
        guard shouldWrite, let folder else {
            return
        }
        let logger = Logger(subsystem: "io.damao.realcoffee", category: "extension-folder")
        do {
            let outcome = try folder.refresh()
            logger.info("extension folder refresh: \(String(describing: outcome), privacy: .public)")
        } catch {
            logger.error("extension folder refresh failed: \(String(describing: error), privacy: .public)")
        }
    }

    func refresh() throws -> Outcome {
        guard Self.isRealDirectory(bundled) else {
            throw ExtensionFolderError.bundleMissing
        }
        guard FileManager.default.fileExists(atPath: bundled.appendingPathComponent("manifest.json").path) else {
            throw ExtensionFolderError.bundleIncomplete
        }
        removeStaleStaging()
        let exists = Self.itemExists(target)
        if exists, try Self.sameContent(bundled, target) {
            return .unchanged
        }
        let staging = try stage()
        do {
            try swap(staging: staging, targetExisted: exists)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return exists ? .replaced : .created
    }

    func stage() throws -> URL {
        let parent = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.copyItem(at: bundled, to: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return staging
    }

    func swap(staging: URL, targetExisted: Bool) throws {
        let flag = targetExisted ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(staging.path, target.path, flag) == 0 else {
            throw ExtensionFolderError.swapFailed(errno)
        }
        if targetExisted {
            try? FileManager.default.removeItem(at: staging)
        }
    }

    func removeStaleStaging() {
        let parent = target.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        for name in names where name.hasPrefix(Self.stagingPrefix) {
            try? FileManager.default.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    static func sameContent(_ lhs: URL, _ rhs: URL) throws -> Bool {
        guard isRealDirectory(lhs), isRealDirectory(rhs) else {
            return false
        }
        let left = try snapshot(lhs)
        let right = try snapshot(rhs)
        guard left.keys == right.keys else {
            return false
        }
        for (path, leftEntry) in left {
            guard let rightEntry = right[path], leftEntry.isDirectory == rightEntry.isDirectory else {
                return false
            }
            if leftEntry.isDirectory {
                continue
            }
            guard leftEntry.size == rightEntry.size,
                  try Data(contentsOf: leftEntry.url) == Data(contentsOf: rightEntry.url) else {
                return false
            }
        }
        return true
    }

    private struct Entry {
        let url: URL
        let isDirectory: Bool
        let size: Int
    }

    private static func snapshot(_ unresolvedRoot: URL) throws -> [String: Entry] {
        let root = unresolvedRoot.resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: nil
        ) else {
            throw ExtensionFolderError.bundleMissing
        }
        let rootCount = root.pathComponents.count
        var entries: [String: Entry] = [:]
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: Set(keys))
            entries[url.resolvingSymlinksInPath().pathComponents.dropFirst(rootCount).joined(separator: "/")] = Entry(
                url: url,
                isDirectory: values.isDirectory == true,
                size: values.fileSize ?? 0
            )
        }
        return entries
    }

    private static func itemExists(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        return type == .typeDirectory
    }
}
