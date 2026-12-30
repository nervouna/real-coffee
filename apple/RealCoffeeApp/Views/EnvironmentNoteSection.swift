import AppKit
import SwiftUI

struct EnvironmentNoteSection: View {
    let note: EnvironmentNote
    @State private var copied: EnvironmentNote.Copy?

    var body: some View {
        let rows = note.rows
        let source = note.sourceText
        if !rows.isEmpty || source != nil {
            content(rows: rows, source: source)
        }
    }

    private func content(rows: [EnvironmentNote.Row], source: String?) -> some View {
        GroupBox("Environment") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if source != nil {
                        Text("Plaintext source")
                            .foregroundStyle(.secondary)
                    } else {
                        Text(rows.count == 1 ? "1 variable" : "\(rows.count) variables")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    EnvironmentButton(
                        title: source == nil ? "View Source" : "Hide Source",
                        identifier: "environmentSourceToggle"
                    ) {
                        note.toggleSource()
                    }
                    EnvironmentButton(title: copied == .all ? "Copied" : "Copy All") {
                        copy(.all)
                    }
                    .help("Copy the original source")
                    if note.canExport {
                        EnvironmentButton(title: "Export .env…", action: export)
                            .disabled(note.exportState.exporting)
                            .help("Save the original source as a plaintext file")
                    }
                }
                if let exportError = note.exportState.error {
                    Text(exportError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                if let source {
                    Divider()
                    EnvironmentText(text: source)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ForEach(rows) { row in
                        Divider()
                        variable(row)
                    }
                }
            }
            .padding(6)
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copied = nil
        }
    }

    private func variable(_ row: EnvironmentNote.Row) -> some View {
        let line = row.id
        let target = "\(row.name), line \(line)"
        let label = row.isDuplicate ? "Duplicate name on line \(line)" : "Line \(line)"
        let reveal = row.value == nil ? "Reveal" : "Hide"
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                EnvironmentText(text: row.name, keyLabel: label)
                    .fixedSize(horizontal: false, vertical: true)
                if row.isDuplicate {
                    Label("Duplicate name on line \(line)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                EnvironmentText(text: row.displayValue, maskedValue: row.value == nil ? row.accessibilityValue : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                note.toggle(line)
            } label: {
                Image(systemName: row.value == nil ? "eye" : "eye.slash")
            }
            .help(reveal)
            .accessibilityLabel("\(reveal) \(target)")
            Button {
                copy(.value(line))
            } label: {
                Image(systemName: copied == .value(line) ? "checkmark" : "doc.on.doc")
            }
            .help("Copy Value")
            .accessibilityLabel("Copy Value for \(target)")
            Button {
                copy(.assignment(line))
            } label: {
                Image(systemName: copied == .assignment(line) ? "checkmark" : "equal.square")
            }
            .help("Copy Assignment (KEY=VALUE)")
            .accessibilityLabel("Copy Assignment for \(target)")
        }
        .buttonStyle(.borderless)
        .accessibilityElement(children: .contain)
    }

    private func export() {
        let state = note.exportState
        guard !state.exporting, let window = NSApp.keyWindow, let request = note.beginExport() else { return }
        state.exporting = true
        state.error = nil
        Task {
            defer { state.exporting = false }
            do {
                try await request.present(in: window)
            } catch let failure as EnvironmentExport.Failure {
                switch failure {
                case .cleanup, .recovery, .verification:
                    let alert = NSAlert()
                    alert.alertStyle = .critical
                    alert.messageText = "Check the export folder"
                    alert.informativeText = failure.localizedDescription
                    alert.beginSheetModal(for: window, completionHandler: nil)
                case .destination, .write, .panel:
                    if request.isAuthorized { state.error = failure.localizedDescription }
                }
            } catch {
                if request.isAuthorized && !Task.isCancelled {
                    state.error = EnvironmentExport.Failure.write.localizedDescription
                }
            }
        }
    }

    private func copy(_ target: EnvironmentNote.Copy) {
        if note.copy(target) {
            copied = target
        }
    }
}

private struct EnvironmentButton: NSViewRepresentable {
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

private struct EnvironmentText: NSViewRepresentable {
    let text: String
    var keyLabel: String?
    var maskedValue: String?

    final class Field: NSTextField {
        var maskedValue: String?

        override func isAccessibilityElement() -> Bool {
            true
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            .staticText
        }

        override func accessibilityValue() -> String? {
            maskedValue ?? stringValue
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.isEditable = false
        field.isSelectable = false
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.cell?.wraps = true
        field.lineBreakMode = .byCharWrapping
        field.maximumNumberOfLines = 0
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let key = keyLabel != nil
        let size = key ? NSFont.smallSystemFontSize : NSFont.systemFontSize
        field.font = .monospacedSystemFont(ofSize: size, weight: key ? .semibold : .regular)
        field.textColor = key ? .secondaryLabelColor : .labelColor
        field.maskedValue = maskedValue
        field.stringValue = text
        field.setAccessibilityLabel(keyLabel)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        guard width > 0 else { return .zero }
        let size = nsView.sizeThatFits(CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: width, height: size.height.rounded(.up))
    }

    static func dismantleNSView(_ field: Field, coordinator: ()) {
        field.stringValue = ""
        field.maskedValue = nil
        field.setAccessibilityLabel(nil)
    }
}
