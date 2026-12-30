import CoreTransferable
import Foundation
import Observation
import RealCoffeeKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class iOSEnvironmentExport {
    struct Document: Transferable {
        static let contentType = [UTType.utf8PlainText, .text].first { type in
            type.preferredFilenameExtension == nil
        } ?? .data

        let request: UUID
        fileprivate weak var export: iOSEnvironmentExport?

        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation<Document>(exportedContentType: contentType) { document in
                try await document.contents()
            }
        }

        @MainActor
        func contents() throws -> Data {
            guard let export else { throw CancellationError() }
            return try export.takeContents(for: request)
        }
    }

    private enum Phase {
        case warning, picker, handedOff, dismissed
    }

    private struct Pending {
        let id = UUID()
        let actions: iOSEnvironmentActions
        var phase = Phase.warning
    }

    private var pending: Pending?
    var showsFailure = false

    var request: UUID? { pending?.id }
    var isExpired: Bool { pending?.actions.canExport == false }

    var warning: UUID? {
        guard pending?.phase == .warning, !isExpired else { return nil }
        return request
    }

    var document: Document? {
        guard let pending, pending.phase == .picker || pending.phase == .handedOff,
              pending.actions.canExport else { return nil }
        return Document(request: pending.id, export: self)
    }

    @discardableResult
    func stage(_ actions: iOSEnvironmentActions) -> UUID? {
        guard pending == nil, actions.canExport else { return nil }
        actions.access.store.recordUserActivity()
        showsFailure = false
        pending = Pending(actions: actions)
        return request
    }

    @discardableResult
    func dismissWarning(_ id: UUID) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, self.pending?.phase == .warning else { return }
            self.cancel(id)
        }
    }

    func confirm(_ id: UUID) {
        guard let pending, pending.id == id, pending.phase == .warning else { return }
        guard pending.actions.canExport else {
            cancel(id)
            return
        }
        pending.actions.access.store.recordUserActivity()
        self.pending?.phase = .picker
    }

    private func takeContents(for id: UUID) throws -> Data {
        guard let pending, pending.id == id, pending.phase == .picker else { throw CancellationError() }
        guard !Task.isCancelled, pending.actions.canExport,
              let source = pending.actions.access.item?.notes, analyzeDotenv(source: source).kind == .complete
        else {
            cancel(id)
            throw CancellationError()
        }
        let bytes = Data(source.utf8)
        guard !Task.isCancelled else {
            cancel(id)
            throw CancellationError()
        }
        self.pending?.phase = .handedOff
        return bytes
    }

    func dismissPicker(_ id: UUID) {
        guard request == id, pending?.phase == .picker || pending?.phase == .handedOff else { return }
        pending?.phase = .dismissed
    }

    func finish(_ result: Result<URL, any Error>, request id: UUID) {
        guard let pending, pending.id == id, pending.phase != .warning else { return }
        defer { self.pending = nil }
        guard pending.actions.canExport, case .failure(let error) = result,
              !(error is CancellationError), (error as? CocoaError)?.code != .userCancelled else { return }
        showsFailure = true
    }

    func cancel(_ id: UUID) {
        if request == id { pending = nil }
    }

    func close() {
        pending = nil
        showsFailure = false
    }
}
