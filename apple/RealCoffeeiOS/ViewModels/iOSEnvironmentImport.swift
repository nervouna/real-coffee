import Foundation
import Observation
import RealCoffeeKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class iOSEnvironmentImport {
    enum Failure: Error, Equatable {
        case single, paste, file, text, size

        var message: String {
            switch self {
            case .single: "Select one document or paste one block of text."
            case .paste: "Couldn’t paste the text. Copy plain text and try again, or choose a file."
            case .file: "Couldn’t read the document. Choose a readable file or paste its text."
            case .text: "Use a nonempty UTF-8 text document without binary data."
            case .size: "Use a document of up to \(EnvironmentImportPolicy.maximumUTF8Bytes) UTF-8 bytes."
            }
        }
    }

    private enum Phase {
        case idle, picker, loading, editing, closed
    }

    private static let editorPrefix = "import-environment-"
    static let pasteTypes: [UTType] = [.utf8PlainText, .plainText]
    let mode: ItemEditorMode
    private let store: VaultStore
    private let model: VaultSplitViewModel
    private let initialFolderID: String?
    private var phase = Phase.idle
    private(set) var request = UUID()
    private(set) var failure: Failure?
    private(set) var source: iOSEnvironmentSource?
    @ObservationIgnored private var operation: Task<Void, Never>?

    init?(store: VaultStore, model: VaultSplitViewModel) {
        guard store.status == .unlocked, model.presentedEditorMode == nil, !model.isNewFolderSheetPresented else {
            return nil
        }
        self.store = store
        self.model = model
        initialFolderID = Self.currentFolderID(store: store, model: model)
        mode = ItemEditorMode(
            id: Self.editorPrefix + UUID().uuidString,
            draft: ItemEditorViewModel(creating: .secureNote),
            access: nil
        )
        mode.draft.bind(to: store)
        model.presentedEditorMode = mode
        store.recordUserActivity()
    }

    deinit {
        operation?.cancel()
    }

    static func isImport(_ mode: ItemEditorMode?) -> Bool {
        mode?.id.hasPrefix(editorPrefix) == true
    }

    private static func currentFolderID(store: VaultStore, model: VaultSplitViewModel) -> String? {
        let id: String?
        if case .folder(let folder) = model.selectedSection {
            id = folder
        } else {
            id = model.selectedFolderId
        }
        guard let id else { return nil }
        return store.folders.first { $0.id.utf8.elementsEqual(id.utf8) }?.id
    }

    func belongs(to store: VaultStore, model: VaultSplitViewModel) -> Bool {
        self.store === store && self.model === model
    }

    var presentation: Binding<ItemEditorMode?> {
        Binding(
            get: { self.isCurrent ? self.mode : nil },
            set: { if $0 == nil { self.close() } }
        )
    }

    var isCurrent: Bool {
        phase != .closed && model.presentedEditorMode?.draft === mode.draft && mode.draft.cipherType == .secureNote
            && mode.draft.state(for: mode.access, in: store) == .current
    }

    var isLoading: Bool { phase == .loading }
    var isPicking: Bool { phase == .picker }

    private func accepts(_ token: UUID, in phase: Phase) -> Bool {
        guard request == token, self.phase == phase else { return false }
        guard isCurrent else {
            close()
            return false
        }
        return true
    }

    func chooseFile(_ token: UUID) -> Bool {
        guard accepts(token, in: .idle) else { return false }
        store.recordUserActivity()
        failure = nil
        phase = .picker
        return true
    }

    func cancelPicker(_ token: UUID) {
        guard accepts(token, in: .picker) else { return }
        reset()
    }

    @discardableResult
    func receive(
        _ result: Result<[URL], any Error>,
        request token: UUID,
        reader: iOSEnvironmentFileReader = iOSEnvironmentFileReader()
    ) -> Task<Void, Never>? {
        guard accepts(token, in: .picker) else { return nil }
        guard case .success(let files) = result else {
            reset(.file)
            return nil
        }
        guard files.count == 1, let file = files.first else {
            reset(.single)
            return nil
        }
        return load(token) { try await reader.read(file) }
    }

    @discardableResult
    func paste(_ providers: [NSItemProvider], request token: UUID) -> Task<Void, Never>? {
        guard accepts(token, in: .idle) else { return nil }
        guard providers.count == 1, let provider = providers.first else {
            reset(providers.isEmpty ? .paste : .single)
            return nil
        }
        let type = Self.pasteTypes.first { provider.hasItemConformingToTypeIdentifier($0.identifier) }
        guard let type else {
            reset(.paste)
            return nil
        }
        return load(token) {
            let (stream, response) = AsyncStream<Result<Data, Failure>>.makeStream(
                bufferingPolicy: .bufferingOldest(1)
            )
            let progress = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { bytes, error in
                defer { response.finish() }
                guard let bytes, error == nil else { return }
                guard bytes.count <= EnvironmentImportPolicy.maximumUTF8Bytes else {
                    response.yield(.failure(.size))
                    return
                }
                response.yield(.success(bytes))
            }
            var iterator = stream.makeAsyncIterator()
            let result = await iterator.next()
            if Task.isCancelled { progress.cancel() }
            guard let result else { throw Failure.paste }
            return try result.get()
        }
    }

    private func load(_ token: UUID, read: @escaping @MainActor () async throws -> Data) -> Task<Void, Never> {
        store.recordUserActivity()
        failure = nil
        phase = .loading
        let task = Task { [weak self] in
            guard self?.accepts(token, in: .loading) == true else { return }
            do {
                try Task.checkCancellation()
                let bytes = try await read()
                try Task.checkCancellation()
                guard let self, self.accepts(token, in: .loading) else { return }
                try finish(bytes)
            } catch {
                guard let self, self.accepts(token, in: .loading) else { return }
                if Task.isCancelled {
                    reset()
                } else {
                    reset(error as? Failure ?? .file)
                }
            }
        }
        operation = task
        return task
    }

    private func finish(_ bytes: Data) throws {
        guard bytes.count <= EnvironmentImportPolicy.maximumUTF8Bytes else { throw Failure.size }
        guard let text = EnvironmentImportPolicy.source(from: bytes) else { throw Failure.text }
        let folderID = Self.currentFolderID(store: store, model: model)
        if let initialFolderID, folderID?.utf8.elementsEqual(initialFolderID.utf8) == true {
            mode.draft.setInitialFolder(initialFolderID)
        } else {
            mode.draft.setInitialFolder(nil)
        }
        mode.draft.name = ".env"
        mode.draft.notes = text
        source = iOSEnvironmentSource(store: store, mode: mode)
        phase = .editing
        operation = nil
    }

    func cancelLoad(_ token: UUID) {
        guard accepts(token, in: .loading) else { return }
        operation?.cancel()
        reset()
    }

    private func reset(_ error: Failure? = nil) {
        operation = nil
        request = UUID()
        failure = error
        phase = .idle
    }

    func close() {
        guard phase != .closed else { return }
        phase = .closed
        operation?.cancel()
        operation = nil
        source?.close()
        source = nil
        if model.presentedEditorMode?.draft === mode.draft {
            model.presentedEditorMode = nil
        }
    }
}
