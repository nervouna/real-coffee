import SwiftUI

struct iOSEnvironmentNoteSection: View {
    let actions: iOSEnvironmentActions
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.variableSearch) private var variableSearch
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        if actions.isAvailable {
            let rows = actions.rows(matching: query)
            iOSDetailGroup("Variables") {
                searchField
                if rows.isEmpty {
                    Text("No matching variables")
                        .foregroundStyle(.secondary)
                        .detailRow()
                } else {
                    LazyVStack(spacing: pixelLength) {
                        ForEach(rows) { row in
                            variable(row)
                        }
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: iOSLayout.controlGap) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Find Variable", text: $query)
                .focused($focused)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .accessibilityLabel("Find Variable")
                .onAppear {
                    variableSearch?.install(actions) { [focus = $focused] in focus.wrappedValue = true }
                }
                .onDisappear {
                    variableSearch?.remove(actions.note)
                    focused = false
                    query = ""
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: iOSLayout.detailActionSize, height: iOSLayout.detailActionSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Clear variable search")
            }
        }
        .detailRow()
    }

    private func variable(_ row: EnvironmentNote.Row) -> some View {
        let title = row.isDuplicate ? "\(row.name), line \(row.id)" : row.name
        let revealed = row.value != nil
        let menu = iOSDetailRowMenu(variableIsRevealed: revealed)
        let handlers = actions.handlers(for: row)
        return HStack(spacing: .zero) {
            iOSDetailRowTap(
                menu: menu, title: title, spokenValue: row.accessibilityValue, handlers: handlers
            ) {
                VStack(alignment: .leading, spacing: iOSLayout.labelGap) {
                    Text(verbatim: row.name)
                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if row.isDuplicate {
                        Label("Duplicate on line \(row.id)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(verbatim: row.displayValue)
                        .font(.system(.body, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .detailRowMenu(menu, handlers: handlers)
            iOSRevealButton(isRevealed: revealed, target: title) {
                handlers.toggleReveal?()
            }
            Menu {
                if actions.isAvailable {
                    menu.buttons { action in
                        handlers.perform(action, menu: menu, access: actions.access.scope) { _ in }
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3.weight(.medium))
                    .frame(width: iOSLayout.detailActionSize, height: iOSLayout.detailActionSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Actions for \(title)")
        }
        .detailRow()
    }
}
