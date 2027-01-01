import AppKit
import SwiftUI

struct NativeButton: NSViewRepresentable {
    let title: String
    var identifier: String?
    let action: @MainActor () -> Void

    @MainActor
    final class Coordinator: NSObject {
        var action: (@MainActor () -> Void)?

        @objc func press(_ sender: NSButton) {
            action?()
        }
    }

    final class Control: NSButton {
        override func accessibilityPerformPress() -> Bool {
            guard isEnabled, !isHiddenOrHasHiddenAncestor, let window, window.attachedSheet == nil,
                  let target = target as? Coordinator, target.action != nil,
                  let action, action == #selector(Coordinator.press(_:)) else { return false }
            return sendAction(action, to: target)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSButton {
        let button = Control(frame: .zero)
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = .push
        button.target = context.coordinator
        button.action = #selector(Coordinator.press(_:))
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.title = title
        button.isEnabled = context.environment.isEnabled
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityIdentifier(identifier)
        button.setAccessibilityLabel(title)
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) {
        coordinator.action = nil
        button.target = nil
        button.action = nil
    }
}

struct NativeLabel: NSViewRepresentable {
    let text: String
    var style: NSFont.TextStyle = .body
    var weight: NSFont.Weight?
    var secondary = false
    var wraps = false

    final class Field: NSTextField {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
        override func accessibilityValue() -> String? { stringValue }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.isEditable = false
        field.isSelectable = false
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let font = NSFont.preferredFont(forTextStyle: style)
        if let weight {
            field.font = .systemFont(ofSize: font.pointSize, weight: weight)
        } else {
            field.font = font
        }
        let color: NSColor = secondary ? .secondaryLabelColor : .labelColor
        let highlighted = context.environment.backgroundProminence == .increased
        field.textColor = highlighted ? .alternateSelectedControlTextColor : color
        field.cell?.usesSingleLineMode = !wraps
        field.cell?.wraps = wraps
        field.maximumNumberOfLines = wraps ? 0 : 1
        field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        field.stringValue = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        let natural = nsView.intrinsicContentSize
        guard let width = proposal.width, width < natural.width else { return natural }
        guard width > 0 else { return .zero }
        guard wraps else { return CGSize(width: width, height: natural.height) }
        let size = nsView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height.rounded(.up))
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.stringValue = ""
    }
}
