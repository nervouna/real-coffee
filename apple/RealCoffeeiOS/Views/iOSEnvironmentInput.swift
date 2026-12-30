import RealCoffeeKit
import SwiftUI
import UIKit

private extension iOSEnvironmentSyntax.Role {
    var color: UIColor {
        switch self {
        case .prefix: .systemPurple
        case .key: .systemBlue
        case .separator: .systemIndigo
        case .value: .label
        case .quote: .systemBrown
        case .comment: .secondaryLabel
        }
    }
}

struct iOSEnvironmentSourceSheet: View {
    let source: iOSEnvironmentSource
    @Environment(\.dismiss) private var dismiss

    private func finish() {
        guard !source.isClosed else { return }
        source.close()
        dismiss()
    }

    var body: some View {
        ZStack {
            if let mode = source.mode {
                iOSItemEditorSheet(store: source.store, mode: mode, source: source)
            } else if source.text != nil {
                NavigationStack {
                    iOSEnvironmentInput(source: source)
                        .navigationTitle("View Source")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done", action: finish)
                            }
                            if source.canBeginEditing {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Edit") { source.beginEditing() }
                                }
                            }
                        }
                }
            }
        }
        .onChange(of: source.text == nil, initial: true) { _, unavailable in
            if unavailable, source.mode == nil { finish() }
        }
        .onDisappear {
            if source.mode == nil { source.close() }
        }
    }
}

struct iOSEnvironmentInput: UIViewRepresentable {
    let source: iOSEnvironmentSource
    var expanded = false

    func makeUIView(context: Context) -> UIStackView {
        makeStack()
    }

    func makeStack() -> UIStackView {
        let stack = UIStackView()
        stack.axis = .vertical
        guard source.text != nil else {
            source.input?.detach()
            return stack
        }
        guard source.expandsNotes == expanded else { return stack }
        let input = source.input ?? iOSEnvironmentTextView(frame: .zero, textContainer: nil)
        if source.input == nil { input.attach(to: source) }
        input.mount(in: stack, expanded: expanded)
        return stack
    }

    func updateUIView(_ view: UIStackView, context: Context) {
        guard let input = source.input, input.superview === view, source.expandsNotes == expanded else { return }
        input.synchronize(enabled: context.environment.isEnabled)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIStackView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let height = proposal.height, height.isFinite else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ view: UIStackView, coordinator: ()) {
        guard let input = view.arrangedSubviews.first as? iOSEnvironmentTextView, input.superview === view else { return }
        input.unmount()
    }
}

final class iOSEnvironmentTextView: UITextView, UITextViewDelegate {
    let notices = UITextView()
    private(set) var highlighting: Task<Void, Never>?
    private(set) var numbers: [Int: UILabel] = [:]
    private var starts: [Int] = []
    private weak var owner: iOSEnvironmentSource?
    private var composing = false
    private var expanded = false

    private var active: iOSEnvironmentSource? {
        guard let owner, owner.input === self else { return nil }
        return owner
    }

    fileprivate func mount(in stack: UIStackView, expanded: Bool) {
        self.expanded = expanded
        stack.addArrangedSubview(self)
        stack.addArrangedSubview(notices)
    }

    fileprivate func unmount() {
        guard let source = active, source.text != nil, source.expandsNotes != expanded else {
            detach()
            return
        }
        removeFromSuperview()
        notices.removeFromSuperview()
    }

    func attach(to source: iOSEnvironmentSource) {
        source.input?.detach()
        owner = source
        source.input = self
        accessibilityIdentifier = "environmentSource"
        accessibilityLabel = "Configuration source"
        font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: .monospacedSystemFont(ofSize: 15, weight: .regular)
        )
        adjustsFontForContentSizeCategory = true
        textColor = .label
        backgroundColor = .systemBackground
        textContainerInset = UIEdgeInsets(top: 12, left: 46, bottom: 16, right: 8)
        textContainer.lineBreakMode = .byCharWrapping
        textContainer.widthTracksTextView = true
        keyboardDismissMode = .interactive
        autocapitalizationType = .none
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        allowsEditingTextAttributes = false
        textDragInteraction?.isEnabled = false
        if #available(iOS 18.0, *) { writingToolsBehavior = .none }
        notices.font = .preferredFont(forTextStyle: .footnote)
        notices.adjustsFontForContentSizeCategory = true
        notices.isEditable = false
        notices.isSelectable = false
        notices.backgroundColor = .secondarySystemBackground
        notices.textColor = .secondaryLabel
        let height = notices.heightAnchor.constraint(equalToConstant: 60)
        height.priority = .defaultHigh
        height.isActive = true
        notices.isHidden = true
        delegate = self
        synchronize(enabled: true)
    }

    func synchronize(enabled: Bool) {
        guard let source = active, let body = source.text else {
            detach()
            return
        }
        let editable = enabled && source.isEditable
        if isEditable != editable { isEditable = editable }
        guard markedTextRange == nil, !composing else { return }
        if !text.utf8.elementsEqual(body.utf8) {
            text = body
            clearUndoHistory()
            schedule()
        } else if highlighting == nil {
            schedule()
        }
    }

    private func clearUndoHistory() {
        guard let undoManager else { return }
        if undoManager === next?.undoManager {
            undoManager.removeAllActions(withTarget: self)
        } else {
            undoManager.removeAllActions()
        }
    }

    func detach() {
        if owner?.input === self { owner?.input = nil }
        owner = nil
        delegate = nil
        clearSyntax()
        if markedTextRange != nil { super.unmarkText() }
        resignFirstResponder()
        isEditable = false
        isSelectable = false
        text = ""
        clearUndoHistory()
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        guard active?.isEditable == true else { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        isEditable && active?.isEditable == true
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard isEditable, active?.isEditable == true else { return }
        if markedTextRange == nil { clearSyntax() }
        composing = true
        super.setMarkedText(markedText, selectedRange: selectedRange)
        composing = false
        if markedTextRange == nil { textViewDidChange(self) }
    }

    override func unmarkText() {
        let wasMarked = markedTextRange != nil
        super.unmarkText()
        if wasMarked { textViewDidChange(self) }
    }

    func textViewDidChange(_ textView: UITextView) {
        guard !composing, markedTextRange == nil else { return }
        guard isEditable, let source = active, source.isEditable else {
            synchronize(enabled: false)
            return
        }
        source.update(text, from: self)
        schedule()
    }

    private func clearSyntax() {
        highlighting?.cancel()
        highlighting = nil
        notices.text = nil
        notices.isHidden = true
        starts.removeAll()
        for label in numbers.values { label.removeFromSuperview() }
        numbers.removeAll()
        if let manager = textLayoutManager, let range = manager.textContentManager?.documentRange, !range.isEmpty {
            manager.removeRenderingAttribute(.foregroundColor, for: range)
        }
    }

    private func schedule() {
        clearSyntax()
        highlighting = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            guard let body = active?.text else {
                detach()
                return
            }
            guard markedTextRange == nil, text.utf8.elementsEqual(body.utf8) else { return }
            render(iOSEnvironmentSyntax(body))
        }
    }

    private func render(_ syntax: iOSEnvironmentSyntax) {
        guard let manager = textLayoutManager, let content = manager.textContentManager else { return }
        let origin = content.documentRange.location
        for span in syntax.spans {
            guard let start = content.location(origin, offsetBy: span.range.location),
                  let end = content.location(start, offsetBy: span.range.length),
                  let range = NSTextRange(location: start, end: end)
            else { continue }
            manager.addRenderingAttribute(.foregroundColor, value: span.role.color, for: range)
        }
        starts = syntax.lineStarts
        notices.text = syntax.diagnostics.joined(separator: "\n")
        notices.isHidden = syntax.diagnostics.isEmpty
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !starts.isEmpty, !bounds.isEmpty, markedTextRange == nil else { return }
        let top = CGPoint(x: textContainerInset.left, y: bounds.minY)
        let first = closestPosition(to: top) ?? beginningOfDocument
        let offset = self.offset(from: beginningOfDocument, to: first)
        let index = starts.lastIndex(where: { $0 <= offset }) ?? 0
        var visible: [Int: UILabel] = [:]
        for i in index..<starts.count {
            guard let location = position(from: beginningOfDocument, offset: starts[i]) else { break }
            let caret = caretRect(for: location)
            if caret.minY > bounds.maxY { break }
            guard caret.maxY >= bounds.minY else { continue }
            let number = i + 1
            let label = numbers[number] ?? makeNumber(number)
            label.frame = CGRect(x: 2, y: caret.minY, width: textContainerInset.left - 8, height: caret.height)
            visible[number] = label
        }
        for (number, label) in numbers where visible[number] == nil {
            label.removeFromSuperview()
        }
        numbers = visible
    }

    private func makeNumber(_ number: Int) -> UILabel {
        let label = UILabel()
        label.isAccessibilityElement = false
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.textColor = .secondaryLabel
        label.textAlignment = .right
        label.adjustsFontSizeToFitWidth = true
        label.text = String(number)
        addSubview(label)
        return label
    }
}
