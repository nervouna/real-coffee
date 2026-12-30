import Darwin
import Foundation
import RealCoffeeKit

enum EnvironmentImport {
    enum Origin {
        case paste, file
    }

    static func source(_ bytes: Data, from origin: Origin) -> String? {
        guard let text = EnvironmentImportPolicy.source(from: bytes) else { return nil }
        if origin == .paste, analyzeDotenv(source: text).kind == .ordinary { return nil }
        return text
    }

    static func read(_ url: URL) -> Data? {
        guard url.isFileURL, url.baseURL == nil, (url.host ?? "").isEmpty || url.host == "localhost",
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              !url.hasDirectoryPath, url.path.hasPrefix("/"), !url.path.hasPrefix("//") else { return nil }
        let path = url.path(percentEncoded: true).lowercased()
        guard !path.contains("%00"), !path.contains("%2f") else { return nil }
        let name = url.lastPathComponent
        guard name == ".env" || name.hasPrefix(".env.") && name.count > 5 else { return nil }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        }
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var info = stat()
        var volume = statfs()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size > 0, info.st_size <= EnvironmentImportPolicy.maximumUTF8Bytes,
              fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let size = Int(info.st_size)
        var bytes = Data(count: size + 1)
        let complete = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let start = buffer.baseAddress else { return false }
            var offset = 0
            while offset <= size {
                let count = Darwin.read(descriptor, start.advanced(by: offset), buffer.count - offset)
                if count < 0 { return false }
                if count == 0 { return offset == size }
                offset += count
            }
            return false
        }
        var after = stat()
        guard complete, fstat(descriptor, &after) == 0, after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { return nil }
        bytes.removeLast()
        return bytes
    }
}
