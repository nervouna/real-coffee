import AppKit
import RealCoffeeKit
import SwiftUI

struct EnvironmentSourceEditor: NSViewRepresentable {
    let session: ItemEditorSession

    func makeCoordinator() -> EnvironmentSourceTextView {
        EnvironmentSourceTextView(usingTextLayoutManager: false)
    }

    func makeNSView(context: Context) -> NSStackView {
        context.coordinator.attach(to: session)
    }

    func updateNSView(_ view: NSStackView, context: Context) {
        context.coordinator.synchronize(enabled: context.environment.isEnabled)
    }

    static func dismantleNSView(_ view: NSStackView, coordinator: EnvironmentSourceTextView) {
        coordinator.detach()
    }
}

final class EnvironmentSourceTextView: NSTextView {
    let diagnostics = NSTextField(wrappingLabelWithString: "")
    private(set) var highlighting: Task<Void, Never>?
    private let history = UndoManager()
    private weak var session: ItemEditorSession?
    private var synchronizing = false

    override var undoManager: UndoManager? { history }

    private var visibleDraft: ItemEditorViewModel? {
        guard let session, session.sourceEditor === self, session.draftState.showsDraft,
              session.draft.cipherType == .secureNote else { return nil }
        return session.draft
    }

    func attach(to session: ItemEditorSession) -> NSStackView {
        session.sourceEditor?.detach()
        synchronizing = true
        self.session = session
        session.sourceEditor = self
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        usesFontPanel = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        if #available(macOS 15.0, *) {
            writingToolsBehavior = .none
        }
        setAccessibilityLabel("Notes")
        font = .systemFont(ofSize: NSFont.systemFontSize)
        textColor = .textColor
        drawsBackground = false
        textContainerInset = NSSize(width: 4, height: 6)
        isHorizontallyResizable = false
        isVerticallyResizable = true
        autoresizingMask = [.width]
        textContainer?.widthTracksTextView = true

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 144))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        minSize = .zero
        maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        frame.size = scroll.contentSize
        textContainer?.containerSize = NSSize(width: frame.width, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = self

        diagnostics.translatesAutoresizingMaskIntoConstraints = false
        diagnostics.font = .preferredFont(forTextStyle: .callout)
        diagnostics.textColor = .secondaryLabelColor
        diagnostics.maximumNumberOfLines = 2
        diagnostics.lineBreakMode = .byTruncatingTail
        diagnostics.isHidden = true
        let stack = NSStackView(views: [scroll, diagnostics])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        history.removeAllActions()
        synchronizing = false
        synchronize(enabled: true)
        return stack
    }

    func synchronize(enabled: Bool) {
        guard let draft = visibleDraft else {
            detach()
            return
        }
        let editable = enabled && session?.submitting == false && !draft.isSaving
        if isEditable != editable { isEditable = editable }
        guard !hasMarkedText(), !string.utf8.elementsEqual(draft.notes.utf8) else { return }
        replaceDocument(with: draft.notes)
        scheduleHighlighting()
    }

    func detach() {
        if session?.sourceEditor === self { session?.sourceEditor = nil }
        session = nil
        clearHighlighting()
        replaceDocument(with: "")
        isEditable = false
    }

    private func replaceDocument(with text: String) {
        synchronizing = true
        history.disableUndoRegistration()
        if hasMarkedText() { unmarkText() }
        string = text
        history.enableUndoRegistration()
        history.removeAllActions()
        synchronizing = false
    }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard isEditable, let draft = visibleDraft, !draft.isSaving, session?.submitting == false else { return false }
        guard type == .string else { return super.readSelection(from: board, type: type) }
        guard let storage = textStorage, let bytes = board.data(forType: .string) else { return false }
        let value = String(decoding: bytes, as: UTF8.self)
        let range = rangeForUserTextChange
        guard range.location != NSNotFound, value.utf8.elementsEqual(bytes) else { return false }
        breakUndoCoalescing()
        guard shouldChangeText(in: range, replacementString: value) else { return false }
        storage.replaceCharacters(in: range, with: value)
        setSelectedRange(NSRange(location: range.location + value.utf16.count, length: 0))
        didChangeText()
        breakUndoCoalescing()
        return true
    }

    override func didChangeText() {
        super.didChangeText()
        commitText()
    }

    override func setMarkedText(_ text: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard isEditable, let draft = visibleDraft, !draft.isSaving, session?.submitting == false else { return }
        clearHighlighting()
        super.setMarkedText(text, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        let marked = hasMarkedText()
        super.unmarkText()
        if marked { commitText() }
    }

    private func commitText() {
        guard !synchronizing else { return }
        guard let draft = visibleDraft else {
            detach()
            return
        }
        guard !hasMarkedText() else { return }
        guard isEditable, !draft.isSaving, session?.submitting == false else {
            synchronize(enabled: false)
            return
        }
        draft.notes = string
        scheduleHighlighting()
    }

    private func clearHighlighting() {
        highlighting?.cancel()
        highlighting = nil
        diagnostics.stringValue = ""
        diagnostics.toolTip = nil
        diagnostics.isHidden = true
        if let length = textStorage?.length, length > 0 {
            let range = NSRange(location: 0, length: length)
            layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        }
    }

    private func scheduleHighlighting() {
        clearHighlighting()
        highlighting = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            guard let draft = visibleDraft else {
                detach()
                return
            }
            guard !hasMarkedText(), string.utf8.elementsEqual(draft.notes.utf8) else { return }
            highlight(draft.notes)
        }
    }

    private func updateFont(monospaced: Bool) {
        let size = NSFont.systemFontSize
        let face: NSFont = monospaced
            ? .monospacedSystemFont(ofSize: size, weight: .regular)
            : .systemFont(ofSize: size)
        guard font != face else { return }
        let selection = selectedRanges
        let clip = enclosingScrollView?.contentView
        let origin = clip?.bounds.origin
        synchronizing = true
        history.disableUndoRegistration()
        font = face
        if selectedRanges != selection { selectedRanges = selection }
        if let clip, let origin, clip.bounds.origin != origin { clip.scroll(to: origin) }
        history.enableUndoRegistration()
        synchronizing = false
    }

    private func highlight(_ source: String) {
        let analysis = analyzeDotenv(source: source)
        updateFont(monospaced: analysis.kind != .ordinary)
        guard analysis.kind != .ordinary, let layoutManager else { return }
        let bytes = source.utf8
        let count = bytes.count

        func color(_ range: FfiUtf8Range, _ value: NSColor) {
            guard let start = Int(exactly: range.start), let end = Int(exactly: range.endExclusive),
                  start < end, end <= count else { return }
            let lower = bytes.index(bytes.startIndex, offsetBy: start)
            let upper = bytes.index(lower, offsetBy: end - start)
            guard let first = lower.samePosition(in: source.utf16),
                  let last = upper.samePosition(in: source.utf16) else { return }
            let characters = NSRange(first..<last, in: source)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: value, forCharacterRange: characters)
        }

        for row in analysis.occurrences {
            if let prefix = row.exportPrefix { color(prefix, .systemPurple) }
            color(row.name, .systemBlue)
            color(row.equals, .labelColor)
            color(row.valueToken, row.value.start == row.valueToken.start ? .systemTeal : .systemBrown)
        }
        for comment in analysis.comments {
            color(comment, .secondaryLabelColor)
        }
        let messages = analysis.diagnostics.map { diagnostic in
            let line = "Line \(diagnostic.line)"
            switch diagnostic.kind {
            case .missingAssignment: return "\(line) needs an assignment."
            case .invalidName: return "\(line) has an invalid variable name."
            case .unterminatedQuote: return "\(line) has an unclosed quote."
            case .unexpectedSuffix: return "\(line) has extra text after the closing quote."
            case .duplicateName: return "\(line) repeats a variable name."
            }
        }
        diagnostics.stringValue = messages.joined(separator: "\n")
        diagnostics.toolTip = messages.isEmpty ? nil : diagnostics.stringValue
        diagnostics.isHidden = messages.isEmpty
    }
}
