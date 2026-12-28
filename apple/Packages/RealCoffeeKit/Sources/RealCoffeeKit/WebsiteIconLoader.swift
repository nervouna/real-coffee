import CoreGraphics
import Darwin
import Foundation
import ImageIO

private struct WebsiteIconFile: Codable, Sendable {
    let date: Date
    let data: Data?

    static func read(_ url: URL) -> Self? {
        let limit = WebsiteIconHTTP.byteLimit + 1024
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= limit,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: limit + 1), bytes.count == size else { return nil }
        return try? PropertyListDecoder().decode(Self.self, from: bytes)
    }

    func stage(in directory: URL) -> URL? {
        guard let bytes = try? PropertyListEncoder().encode(self) else { return nil }
        let url = directory.appendingPathComponent(".\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            #if os(iOS)
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: url, options: .atomic)
            #endif
            return url
        } catch {
            return nil
        }
    }
}

private final class WebsiteIconEntry: Sendable {
    let date: Date
    let image: CGImage?

    init(_ record: WebsiteIconFile, fallback: String) {
        date = record.date
        image = record.data.flatMap { Self.decode($0, fallback: fallback) }
    }

    func isFresh(at now: Date) -> Bool {
        (0..<86_400).contains(now.timeIntervalSince(date))
    }

    private static func decode(_ data: Data, fallback: String) -> CGImage? {
        let types = [
            "public.png", "public.jpeg", "com.microsoft.ico",
            "com.compuserve.gif", "org.webmproject.webp", "com.microsoft.bmp",
        ]
        guard !data.isEmpty, data.count <= WebsiteIconHTTP.byteLimit,
              WebsiteIconRequest.digest(data) != fallback,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source), types.contains(type as String),
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...1024).contains(width), (1...1024).contains(height)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 128,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        return image
    }
}

@MainActor
final class WebsiteIconLoader {
    private struct Lookup {
        let version: VaultStore.ItemVersion
        let allowed: @MainActor () -> Bool
        let task: Task<CGImage?, Never>
    }

    static let vaultwardenFallbackDigest = "01d7ddb3c3c46ca24f7d911abd32849aa19627c8be515273bdfb98100460aacb"
    private static let writes = DispatchQueue(label: "io.damao.realcoffee.website-icons", qos: .utility)

    private let directory: URL
    private let now: @Sendable () -> Date
    private let fallbackDigest: String
    private let fetch: @MainActor (URL) async -> Data?
    private let memory = NSCache<NSString, WebsiteIconEntry>()
    private var pending: [String: Lookup] = [:]
    private var generation: UInt64 = 0
    private var active = 0
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    static func directory(for environment: AppEnvironment) -> URL {
        let caches: URL
        if case .custom = environment.storagePaths.source {
            caches = environment.storagePaths.baseDirectory.appendingPathComponent("Caches", isDirectory: true)
        } else {
            caches = .cachesDirectory
        }
        let app = Bundle.main.bundleIdentifier ?? AppEnvironment.defaultAppGroupSuffix
        return caches.appending(path: "\(app)/WebsiteIcons", directoryHint: .isDirectory)
    }

    init(
        directory: URL,
        now: @escaping @Sendable () -> Date,
        fallbackDigest: String = WebsiteIconLoader.vaultwardenFallbackDigest,
        fetch: @escaping @MainActor (URL) async -> Data? = { await WebsiteIconHTTP.fetch($0) }
    ) {
        self.directory = directory
        self.now = now
        self.fallbackDigest = fallbackDigest
        self.fetch = fetch
        memory.countLimit = 128
    }

    func invalidate(removeFiles: Bool) {
        generation &+= 1
        memory.removeAllObjects()
        for lookup in pending.values {
            lookup.task.cancel()
        }
        pending.removeAll()
        for waiter in waiting {
            waiter.resume(returning: false)
        }
        waiting.removeAll()
        if removeFiles {
            Self.writes.sync {
                try? FileManager.default.removeItem(at: directory)
            }
        }
    }

    func image(
        for request: WebsiteIconRequest,
        version: VaultStore.ItemVersion,
        verifyIdentity: @escaping @MainActor () async -> Bool,
        allowed: @escaping @MainActor () -> Bool
    ) async -> CGImage? {
        guard !Task.isCancelled, allowed() else { return nil }
        let key = request.key
        let epoch = generation
        let work: Task<CGImage?, Never>
        if let existing = pending[key], existing.allowed() {
            work = existing.task
        } else {
            pending[key]?.task.cancel()
            work = Task { [self] in
                defer {
                    if generation == epoch, pending[key]?.version == version {
                        pending[key] = nil
                    }
                }
                guard !Task.isCancelled, await acquire() else { return nil }
                defer { release() }
                guard !Task.isCancelled, allowed() else { return nil }
                return await load(request, verifyIdentity: verifyIdentity, allowed: allowed)
            }
            pending[key] = Lookup(version: version, allowed: allowed, task: work)
        }
        let image = await work.value
        guard !Task.isCancelled, epoch == generation, allowed() else { return nil }
        return image
    }

    private func acquire() async -> Bool {
        if active < 4 {
            active += 1
            return true
        }
        return await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            active -= 1
        } else {
            waiting.removeFirst().resume(returning: true)
        }
    }

    private func load(
        _ request: WebsiteIconRequest,
        verifyIdentity: @MainActor () async -> Bool,
        allowed: @MainActor () -> Bool
    ) async -> CGImage? {
        @MainActor
        func authorized() async -> Bool {
            guard !Task.isCancelled, allowed(), await verifyIdentity() else { return false }
            return !Task.isCancelled && allowed()
        }

        let url = directory.appendingPathComponent(request.key)
        let fallback = fallbackDigest
        var saved = memory.object(forKey: request.key as NSString)
        if saved == nil {
            saved = try? await BlockingWork.run {
                WebsiteIconFile.read(url).map { WebsiteIconEntry($0, fallback: fallback) }
            }
        }
        guard await authorized() else { return nil }
        if let saved, saved.isFresh(at: now()) {
            memory.setObject(saved, forKey: request.key as NSString)
            return saved.image
        }

        let data = await fetch(request.url)
        guard !Task.isCancelled, allowed() else { return nil }
        let date = now()
        let record = WebsiteIconFile(date: date, data: data)
        let entry = try? await BlockingWork.run { WebsiteIconEntry(record, fallback: fallback) }
        guard let entry, await authorized() else { return nil }

        let file = WebsiteIconFile(date: date, data: entry.image == nil ? nil : data)
        let folder = directory
        let staged: URL? = await withCheckedContinuation { finished in
            Self.writes.async {
                finished.resume(returning: file.stage(in: folder))
            }
        }
        guard await authorized() else {
            if let staged {
                try? FileManager.default.removeItem(at: staged)
            }
            return nil
        }
        if let staged, rename(staged.path, url.path) != 0 {
            try? FileManager.default.removeItem(at: staged)
        }
        memory.setObject(entry, forKey: request.key as NSString)
        return entry.image
    }
}
