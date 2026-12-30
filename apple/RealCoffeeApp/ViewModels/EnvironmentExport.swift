import AppKit
import Darwin
import Observation

@MainActor
final class EnvironmentExport: NSObject, NSOpenSavePanelDelegate {
    @MainActor
    @Observable
    final class State {
        @ObservationIgnored weak var request: EnvironmentExport?
        var exporting = false
        var error: String?
    }

    enum Failure: LocalizedError, Equatable {
        case panel, destination, write, cleanup, recovery, verification

        var errorDescription: String? {
            switch self {
            case .panel: "The save panel could not open. Try exporting again."
            case .destination: "The destination changed or is unsafe. Choose a local file without symbolic links."
            case .write: "Could not save a private file. Check the folder permissions and available space."
            case .cleanup: "A hidden file starting with .realcoffee- may still contain plaintext. Check the chosen folder."
            case .recovery: "Could not restore the original file. Check the chosen file and hidden files starting with .realcoffee- before retrying."
            case .verification: "Could not verify the published file. Check the chosen folder before retrying."
            }
        }
    }

    struct FileOperations: Sendable {
        var write: @Sendable (Int32, Data) throws -> Void = ExportDestination.writeAll
        var publish: @Sendable (Int32, String, String, UInt32) -> Int32 = { folder, temporary, name, flags in
            renameatx_np(folder, temporary, folder, name, flags)
        }
        var truncate: @Sendable (Int32) -> Int32 = { ftruncate($0, 0) }
        var removeStaged: @Sendable (Int32, String) -> Int32 = { unlinkat($0, $1, 0) }
        var removeDisplaced: @Sendable (Int32, String) -> Int32 = { unlinkat($0, $1, 0) }
        var restore: @Sendable (Int32, String, String) -> Int32 = { folder, temporary, name in
            renameatx_np(folder, temporary, folder, name, UInt32(RENAME_SWAP | RENAME_NOFOLLOW_ANY))
        }
    }

    private let source: @MainActor () -> String?
    private(set) weak var panel: NSSavePanel?
    private var destination: ExportDestination?
    private var cancelled = false
    private var finished = false

    init(source: @escaping @MainActor () -> String?) {
        self.source = source
        super.init()
    }

    var isAuthorized: Bool {
        !cancelled && source() != nil
    }

    func makePanel() -> NSSavePanel? {
        guard !finished, !Task.isCancelled, isAuthorized, panel == nil else { return nil }
        let sheet = NSSavePanel()
        sheet.delegate = self
        sheet.prompt = "Export"
        sheet.message = "This file contains every variable in plaintext. Choose a private location."
        sheet.showsHiddenFiles = true
        sheet.showsTagField = false
        sheet.isExtensionHidden = false
        sheet.allowsOtherFileTypes = true
        sheet.nameFieldStringValue = ".env"
        panel = sheet
        return sheet
    }

    func present(in window: NSWindow) async throws {
        guard window.isKeyWindow, window.attachedSheet == nil, let sheet = makePanel() else { return }
        let response = await sheet.beginSheetModal(for: window)
        let url = response == .OK ? sheet.url : nil
        panel = nil
        sheet.orderOut(nil)
        try await finish(response, url: url)
    }

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed okFlag: Bool) -> String? {
        guard let sheet = sender as? NSSavePanel, sheet === panel else { return nil }
        select(filename, in: sheet.directoryURL, confirmed: okFlag)
        return filename
    }

    func select(_ name: String, in directory: URL?, confirmed: Bool) {
        destination = nil
        guard confirmed, !finished, !cancelled, source() != nil, let directory else { return }
        destination = try? ExportDestination(directory: directory, name: name)
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        destination = nil
        let sheet = panel
        panel = nil
        sheet?.cancel(nil)
    }

    private func isCurrent(_ bytes: Data) -> Bool {
        !cancelled && !Task.isCancelled && source()?.utf8.elementsEqual(bytes) == true
    }

    @discardableResult
    func finish(
        _ response: NSApplication.ModalResponse,
        url: URL?,
        operations: FileOperations = FileOperations(),
        afterStaging: @MainActor () async throws -> Void = {}
    ) async throws -> Bool {
        guard !finished, !cancelled else { return false }
        finished = true
        panel = nil
        defer { destination = nil }
        guard response != .cancel, !Task.isCancelled, let text = source() else { return false }
        guard response == .OK else { throw Failure.panel }
        guard let url, let destination, destination.matches(url) else { throw Failure.destination }
        let bytes = Data(text.utf8)
        let stage = try await destination.prepare()
        defer { close(stage.descriptor) }
        var state = ExportDestination.Publication.staged
        do {
            guard isCurrent(bytes) else { throw CancellationError() }
            let version = try await destination.write(bytes, to: stage, using: operations)
            try await afterStaging()
            guard isCurrent(bytes) else { throw CancellationError() }
            try destination.publish(stage, version: version, using: operations, state: &state)
            return true
        } catch {
            switch state {
            case .staged, .restored:
                try await destination.discard(stage, using: operations)
            case .exchanged, .published, .recoveryRequired:
                break
            }
            if error is CancellationError { return false }
            throw error
        }
    }
}

private final class ExportDestination: Sendable {
    typealias Failure = EnvironmentExport.Failure
    typealias FileOperations = EnvironmentExport.FileOperations

    enum Publication {
        case staged, exchanged, restored, published, recoveryRequired
    }

    struct Stage: Sendable {
        let name: String
        let descriptor: Int32
    }

    struct Version: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mode: mode_t
        let modified: timespec
        let changed: timespec

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mode = info.st_mode
            modified = info.st_mtimespec
            changed = info.st_ctimespec
        }

        func identifies(_ info: stat) -> Bool {
            device == info.st_dev && inode == info.st_ino
        }

        func matchesAfterRename(_ other: Self) -> Bool {
            device == other.device && inode == other.inode && size == other.size && mode == other.mode
                && modified.tv_sec == other.modified.tv_sec && modified.tv_nsec == other.modified.tv_nsec
        }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.matchesAfterRename(rhs)
                && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
        }
    }

    private let directory: URL
    private let folder: Int32
    private let name: String
    private let original: Version?

    init(directory: URL, name: String) throws {
        guard Self.isLocal(directory), !name.isEmpty, name != ".", name != "..",
              !name.utf8.contains(0), !name.utf8.contains(UInt8(ascii: "/")) else { throw Failure.destination }
        let descriptor = try Self.openFolder(directory)
        do {
            original = try Self.entry(in: descriptor, named: name)
        } catch {
            close(descriptor)
            throw error
        }
        self.directory = directory
        self.folder = descriptor
        self.name = name
    }

    deinit {
        close(folder)
    }

    private static func isLocal(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: true).lowercased()
        return url.isFileURL && url.baseURL == nil && ((url.host ?? "").isEmpty || url.host == "localhost")
            && url.user == nil && url.password == nil && url.port == nil && url.query == nil && url.fragment == nil
            && path.hasPrefix("/") && !path.hasPrefix("//") && !path.contains("%00") && !path.contains("%2f")
    }

    func matches(_ url: URL) -> Bool {
        let selected = directory.appendingPathComponent(name, isDirectory: false)
        return Self.isLocal(url) && !url.hasDirectoryPath && selected.path.utf8.elementsEqual(url.path.utf8)
    }

    private static func openFolder(_ url: URL) throws -> Int32 {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw Failure.destination }
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) == 0 else {
            close(descriptor)
            throw Failure.destination
        }
        return descriptor
    }

    private static func entry(in folder: Int32, named name: String) throws -> Version? {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw Failure.destination
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw Failure.destination }
        return Version(info)
    }

    private func isCurrentFolder() -> Bool {
        guard let current = try? Self.openFolder(directory) else { return false }
        defer { close(current) }
        var originalFolder = stat()
        var currentFolder = stat()
        return fstat(folder, &originalFolder) == 0 && fstat(current, &currentFolder) == 0
            && Version(originalFolder).identifies(currentFolder)
    }

    private func validate() throws {
        guard isCurrentFolder(), try Self.entry(in: folder, named: name) == original else {
            throw Failure.destination
        }
    }

    private func privateVersion(_ descriptor: Int32, size: off_t) throws -> Version {
        guard let security = filesec_init() else { throw Failure.write }
        defer { filesec_free(security) }
        var info = stat()
        var hasACL: Int32 = 0
        guard fstatx_np(descriptor, &info, security) == 0,
              filesec_query_property(security, FILESEC_ACL, &hasACL) == 0, hasACL == 0,
              info.st_mode == (mode_t(S_IFREG) | 0o600), info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_size == size else { throw Failure.write }
        return Version(info)
    }

    static func writeAll(_ descriptor: Int32, _ bytes: Data) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { throw Failure.write }
            var offset = 0
            while offset < buffer.count {
                try Task.checkCancellation()
                let count = Darwin.write(descriptor, start.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.write }
                offset += count
            }
        }
    }

    func prepare() async throws -> Stage {
        try Task.checkCancellation()
        try validate()
        let temporary = ".realcoffee-\(UUID().uuidString)"
        let descriptor = openat(folder, temporary, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.write }
        return Stage(name: temporary, descriptor: descriptor)
    }

    func write(_ bytes: Data, to stage: Stage, using operations: FileOperations) async throws -> Version {
        guard fchmod(stage.descriptor, 0o600) == 0 else { throw Failure.write }
        let empty = try privateVersion(stage.descriptor, size: 0)
        guard try Self.entry(in: folder, named: stage.name) == empty else { throw Failure.destination }
        try operations.write(stage.descriptor, bytes)
        guard fsync(stage.descriptor) == 0 else { throw Failure.write }
        return try privateVersion(stage.descriptor, size: off_t(bytes.count))
    }

    func discard(_ stage: Stage, using operations: FileOperations) async throws {
        let cleared = operations.truncate(stage.descriptor) == 0
        var info = stat()
        guard fstat(stage.descriptor, &info) == 0 else { throw Failure.cleanup }
        if let current = try? Self.entry(in: folder, named: stage.name), current.identifies(info) {
            guard operations.removeStaged(folder, stage.name) == 0 else { throw Failure.cleanup }
        }
        if !cleared {
            guard fstat(stage.descriptor, &info) == 0, info.st_nlink == 0 else { throw Failure.cleanup }
        }
    }

    private func containsPreparedFile(_ stage: Stage, version: Version, at path: String) -> Bool {
        guard let current = try? privateVersion(stage.descriptor, size: version.size),
              version.matchesAfterRename(current),
              let visible = try? Self.entry(in: folder, named: path) else { return false }
        return visible == current
    }

    func publish(_ stage: Stage, version: Version, using operations: FileOperations, state: inout Publication) throws {
        try validate()
        guard try Self.entry(in: folder, named: stage.name) == version,
              try privateVersion(stage.descriptor, size: version.size) == version else { throw Failure.destination }
        try Task.checkCancellation()
        let operation = original == nil ? RENAME_EXCL : RENAME_SWAP
        let flags = UInt32(operation | RENAME_NOFOLLOW_ANY)
        guard operations.publish(folder, stage.name, name, flags) == 0 else { throw Failure.write }
        guard let original else {
            state = .published
            let selected = isCurrentFolder()
            guard containsPreparedFile(stage, version: version, at: name) else { throw Failure.verification }
            if selected { return }
            guard renameatx_np(folder, name, folder, stage.name, flags) == 0,
                  containsPreparedFile(stage, version: version, at: stage.name) else { throw Failure.verification }
            state = .restored
            throw Failure.destination
        }

        state = .exchanged
        let selected = isCurrentFolder()
        let verified = containsPreparedFile(stage, version: version, at: name)
        let displaced = try? Self.entry(in: folder, named: stage.name)
        let expected = displaced.map { original.matchesAfterRename($0) } == true
        if selected && verified && expected && operations.removeDisplaced(folder, stage.name) == 0 {
            state = .published
            return
        }

        guard containsPreparedFile(stage, version: version, at: name),
              let previous = try? Self.entry(in: folder, named: stage.name),
              (displaced ?? original).matchesAfterRename(previous),
              operations.restore(folder, stage.name, name) == 0,
              let restored = try? Self.entry(in: folder, named: name),
              previous.matchesAfterRename(restored),
              containsPreparedFile(stage, version: version, at: stage.name) else {
            state = .recoveryRequired
            throw Failure.recovery
        }
        state = .restored
        if !selected || !expected { throw Failure.destination }
        throw Failure.write
    }
}
