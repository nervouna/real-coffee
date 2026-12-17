import RealCoffeeKit
import SwiftUI

struct iOSLargeTypeView: View {
    let value: LargeTypeValue
    let onDone: () -> Void

    private static let cellWidth: CGFloat = 40
    private static let cellHeight: CGFloat = 72
    private static let padding: CGFloat = 20

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let layout = LargeTypeLayout(
                    value: value.value,
                    maximumRowLength: Int((proxy.size.width - 2 * Self.padding) / Self.cellWidth)
                )
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 0) {
                                ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                    VStack(spacing: 4) {
                                        Text(display(cell))
                                            .font(.system(size: 40, weight: .medium, design: .monospaced))
                                            .foregroundStyle(color(cell.kind))
                                        Text("\(cell.position)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(width: Self.cellWidth, height: Self.cellHeight)
                                }
                            }
                        }
                    }
                    .padding(Self.padding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .navigationTitle(value.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDone)
                }
            }
        }
    }

    private func display(_ cell: LargeTypeCell) -> String {
        cell.kind == .whitespace ? "\u{2423}" : String(cell.character)
    }

    private func color(_ kind: LargeTypeCharacterKind) -> Color {
        switch kind {
        case .letter: .primary
        case .digit: .blue
        case .symbol: .orange
        case .whitespace: .secondary
        }
    }
}

extension View {
    func iOSLargeTypeContextMenu(
        _ fieldId: String,
        item: FfiVaultItem,
        store: VaultStore,
        splitViewModel: VaultSplitViewModel
    ) -> some View {
        contextMenu {
            if let field = splitViewModel.largeTypeField(id: fieldId, of: item) {
                Button("Show in Large Type", systemImage: "textformat.size") {
                    splitViewModel.showInLargeType(field, of: item, store: store)
                }
            }
        }
    }
}

extension VaultSplitViewModel {
    func iOSLargeTypeAction(
        _ fieldId: String,
        item: FfiVaultItem,
        store: VaultStore
    ) -> (() -> Void)? {
        guard let field = largeTypeField(id: fieldId, of: item) else {
            return nil
        }
        return { [self] in
            showInLargeType(field, of: item, store: store)
        }
    }
}
