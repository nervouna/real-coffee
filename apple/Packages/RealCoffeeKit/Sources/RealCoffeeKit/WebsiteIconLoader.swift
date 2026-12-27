import CoreGraphics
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

    func write(_ url: URL) {
        guard let bytes = try? PropertyListEncoder().encode(self) else { return }
        do {
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            #if os(iOS)
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: url, options: .atomic)
            #endif
        } catch {
            return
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
    static let vaultwardenFallbackDigest = "01d7ddb3c3c46ca24f7d911abd32849aa19627c8be515273bdfb98100460aacb"
    private static let writes = DispatchQueue(label: "io.damao.realcoffee.website-icons", qos: .utility)

    private let directory: URL
    private let now: @Sendable () -> Date
    private let fallbackDigest: String
    private let fetch: @MainActor (URL) async -> Data?
    private let memory = NSCache<NSString, WebsiteIconEntry>()
    private var pending: [String: Task<CGImage?, Never>] = [:]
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
        for task in pending.values {
            task.cancel()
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
        verifyIdentity: @escaping @Sendable () -> Bool,
        allowed: @escaping @MainActor () -> Bool
    ) async -> CGImage? {
        guard !Task.isCancelled, allowed() else { return nil }
        let key = request.key
        let epoch = generation
        let work: Task<CGImage?, Never>
        if let existing = pending[key] {
            work = existing
        } else {
            work = Task { [self] in
                defer {
                    if generation == epoch { pending[key] = nil }
                }
                guard !Task.isCancelled, await acquire() else { return nil }
                defer { release() }
                guard !Task.isCancelled, allowed() else { return nil }
                return await load(request, verifyIdentity: verifyIdentity, allowed: allowed)
            }
            pending[key] = work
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
        verifyIdentity: @escaping @Sendable () -> Bool,
        allowed: @MainActor () -> Bool
    ) async -> CGImage? {
        let url = directory.appendingPathComponent(request.key)
        let fallback = fallbackDigest
        let cached = memory.object(forKey: request.key as NSString)
        let lookup = try? await BlockingWork.run {
            let entry = cached ?? WebsiteIconFile.read(url).map { WebsiteIconEntry($0, fallback: fallback) }
            return (entry: entry, verified: verifyIdentity())
        }
        guard let lookup, lookup.verified, !Task.isCancelled, allowed() else { return nil }
        if let saved = lookup.entry, saved.isFresh(at: now()) {
            memory.setObject(saved, forKey: request.key as NSString)
            return saved.image
        }

        let data = await fetch(request.url)
        guard !Task.isCancelled, allowed() else { return nil }
        let date = now()
        let record = WebsiteIconFile(date: date, data: data)
        let entry = try? await BlockingWork.run { () -> WebsiteIconEntry? in
            let decoded = WebsiteIconEntry(record, fallback: fallback)
            return verifyIdentity() ? decoded : nil
        }
        guard let entry, !Task.isCancelled, allowed() else { return nil }

        let file = WebsiteIconFile(date: date, data: entry.image == nil ? nil : data)
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            Self.writes.async {
                file.write(url)
                finished.resume()
            }
        }
        guard !Task.isCancelled, allowed() else { return nil }
        memory.setObject(entry, forKey: request.key as NSString)
        return entry.image
    }
}
