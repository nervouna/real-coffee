import Foundation
import Observation
import RealCoffeeKit
import UIKit

struct iOSEnvironmentSyntax {
    enum Role {
        case prefix, key, separator, value, quote, comment
    }

    struct Span {
        let role: Role
        let range: NSRange
    }

    let lineStarts: [Int]
    let spans: [Span]
    let diagnostics: [String]

    init(_ text: String) {
        var starts = [0]
        for (offset, unit) in text.utf16.enumerated() where unit == 10 {
            starts.append(offset + 1)
        }
        lineStarts = starts
        let analysis = analyzeDotenv(source: text)
        guard analysis.kind != .ordinary else {
            spans = []
            diagnostics = []
            return
        }

        var tokens: [Span] = []
        let bytes = text.utf8
        let count = bytes.count

        func add(_ role: Role, from lower: UInt64, to upper: UInt64) {
            guard let start = Int(exactly: lower), let end = Int(exactly: upper),
                  start < end, end <= count else { return }
            let a = bytes.index(bytes.startIndex, offsetBy: start)
            let b = bytes.index(bytes.startIndex, offsetBy: end)
            guard let first = a.samePosition(in: text.utf16), let last = b.samePosition(in: text.utf16) else { return }
            tokens.append(Span(role: role, range: NSRange(first..<last, in: text)))
        }

        for row in analysis.occurrences {
            if let prefix = row.exportPrefix {
                add(.prefix, from: prefix.start, to: prefix.endExclusive)
            }
            add(.key, from: row.name.start, to: row.name.endExclusive)
            add(.separator, from: row.equals.start, to: row.equals.endExclusive)
            add(.quote, from: row.valueToken.start, to: row.value.start)
            add(.value, from: row.value.start, to: row.value.endExclusive)
            add(.quote, from: row.value.endExclusive, to: row.valueToken.endExclusive)
        }
        for comment in analysis.comments {
            add(.comment, from: comment.start, to: comment.endExclusive)
        }
        spans = tokens
        diagnostics = analysis.diagnostics.map { diagnostic in
            let line = "Line \(diagnostic.line)"
            switch diagnostic.kind {
            case .missingAssignment: return "\(line) needs an assignment."
            case .invalidName: return "\(line) has an invalid variable name."
            case .unterminatedQuote: return "\(line) has an unclosed quote."
            case .unexpectedSuffix: return "\(line) has extra text after the closing quote."
            case .duplicateName: return "\(line) repeats a variable name."
            }
        }
    }
}

@MainActor
@Observable
final class iOSEnvironmentSource: Identifiable {
    let store: VaultStore
    private let detail: iOSDetailAccess?
    private(set) var mode: ItemEditorMode?
    private(set) var isClosed = false
    private(set) var submitting = false
    var expandsNotes = false
    @ObservationIgnored var input: iOSEnvironmentTextView?

    init?(detail: iOSDetailAccess, editing: Bool) {
        guard detail.canReadFields, let item = detail.item, item.cipherType == .secureNote,
              let notes = item.notes, analyzeDotenv(source: notes).kind == .complete
        else { return nil }
        self.detail = detail
        store = detail.store
        if editing, !beginEditing() { return nil }
    }

    init(store: VaultStore, mode: ItemEditorMode) {
        self.store = store
        self.mode = mode
        detail = nil
        mode.draft.bind(to: store)
    }

    var text: String? {
        guard !isClosed, store.status == .unlocked else { return nil }
        if let detail, !detail.canReadFields { return nil }
        guard let mode else { return detail?.item?.notes }
        guard mode.draft.cipherType == .secureNote,
              mode.draft.state(for: mode.access, in: store) == .current else { return nil }
        return mode.draft.notes
    }

    var canBeginEditing: Bool {
        guard mode == nil, text != nil, let item = detail?.item else { return false }
        return item.deletedDate == nil
    }

    @discardableResult
    func beginEditing() -> Bool {
        guard canBeginEditing, let detail, let item = detail.item else { return false }
        input?.detach()
        let editor = ItemEditorMode.edit(item, access: detail.scope)
        editor.draft.bind(to: store)
        mode = editor
        return true
    }

    var isEditable: Bool {
        !submitting && mode?.draft.isSaving == false && text != nil
    }

    func update(_ value: String, from field: iOSEnvironmentTextView) {
        guard field === input, isEditable, let draft = mode?.draft else { return }
        guard !value.utf8.elementsEqual(draft.notes.utf8) else { return }
        draft.notes = value
        store.recordUserActivity()
    }

    @discardableResult
    func submit(
        onSaved: ((FfiVaultItem) -> Void)?,
        dismiss: @escaping () -> Void
    ) -> Task<Void, Never>? {
        guard let mode, isEditable else { return nil }
        if let input, input.markedTextRange != nil { input.unmarkText() }
        guard input?.markedTextRange == nil else { return nil }
        submitting = true
        return Task {
            defer { submitting = false }
            guard !Task.isCancelled, text != nil, input?.markedTextRange == nil else { return }
            _ = await mode.draft.saveIfCurrent(
                access: mode.access, store: store, onSaved: onSaved, dismiss: dismiss
            )
        }
    }

    var canCancel: Bool {
        guard !isClosed, !submitting, let draft = mode?.draft, !draft.isClosed else { return false }
        return draft.cipherType != .secureNote || !draft.isSaving
    }

    func cancel() -> Bool {
        guard canCancel else { return false }
        close()
        return true
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        input?.detach()
        mode?.draft.cancel()
    }
}
