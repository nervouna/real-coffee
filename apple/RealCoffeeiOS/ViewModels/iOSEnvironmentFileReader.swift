import Darwin
import Foundation
import RealCoffeeKit

struct iOSEnvironmentFileReader: Sendable {
    var startAccess: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stopAccess: @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    var readData: @Sendable (URL) async throws -> Data = { try await CoordinatedRead().read($0) }

    @concurrent
    func read(_ url: URL) async throws -> Data {
        try Task.checkCancellation()
        guard Self.isLocalFile(url), startAccess(url) else { throw iOSEnvironmentImport.Failure.file }
        defer { stopAccess(url) }
        try Task.checkCancellation()
        return try await readData(url)
    }

    private static func isLocalFile(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: true).lowercased()
        return url.isFileURL && url.baseURL == nil && ((url.host ?? "").isEmpty || url.host == "localhost")
            && url.user == nil && url.password == nil && url.port == nil && url.query == nil && url.fragment == nil
            && path.hasPrefix("/") && !path.hasPrefix("//") && !path.contains("%00") && !path.contains("%2f")
    }

    static func readCopy(_ url: URL) throws -> Data {
        guard isLocalFile(url) else { throw iOSEnvironmentImport.Failure.file }
        return try CoordinatedRead.contents(of: url)
    }

    private final class CoordinatedRead: @unchecked Sendable {
        private let coordinator = NSFileCoordinator(filePresenter: nil)

        func read(_ url: URL) async throws -> Data {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                var error: NSError?
                var result: Result<Data, any Error>?
                coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { file in
                    result = Result { try Self.contents(of: file) }
                }
                try Task.checkCancellation()
                guard error == nil, let result else { throw iOSEnvironmentImport.Failure.file }
                return try result.get()
            } onCancel: {
                coordinator.cancel()
            }
        }

        static func contents(of file: URL) throws -> Data {
            try Task.checkCancellation()
            let descriptor = file.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            }
            guard descriptor >= 0 else { throw iOSEnvironmentImport.Failure.file }
            defer { close(descriptor) }

            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size >= 0 else { throw iOSEnvironmentImport.Failure.file }
            guard info.st_size <= EnvironmentImportPolicy.maximumUTF8Bytes else {
                throw iOSEnvironmentImport.Failure.size
            }

            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            let size = Int(info.st_size)
            var data = Data()
            while data.count <= size {
                try Task.checkCancellation()
                guard let chunk = try handle.read(upToCount: size + 1 - data.count), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            var after = stat()
            guard data.count == size, fstat(descriptor, &after) == 0, after.st_size == info.st_size,
                  after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
            else { throw iOSEnvironmentImport.Failure.file }
            return data
        }
    }
}
