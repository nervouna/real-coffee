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
                    Button(source == nil ? "View Source" : "Hide Source") {
                        note.toggleSource()
                    }
                    .accessibilityIdentifier("environmentSourceToggle")
                    Button(copied == .all ? "Copied" : "Copy All") {
                        copy(.all)
                    }
                    .help("Copy the original source")
                }
                if let source {
                    Divider()
                    Text(verbatim: source)
                        .font(.body.monospaced())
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
        let label = row.isDuplicate ? "\(target), duplicate name" : target
        let reveal = row.value == nil ? "Reveal" : "Hide"
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: row.name)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if row.isDuplicate {
                    Label("Duplicate name on line \(line)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: row.displayValue)
                    .font(.body.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: row.accessibilityValue))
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

    private func copy(_ target: EnvironmentNote.Copy) {
        if note.copy(target) {
            copied = target
        }
    }
}
