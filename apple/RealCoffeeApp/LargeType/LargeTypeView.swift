import SwiftUI

enum LargeTypeMetrics {
    static let cellWidth: CGFloat = 56
    static let cellHeight: CGFloat = 104
    static let padding: CGFloat = 40
    static let headerHeight: CGFloat = 48
    static let minimumWidth: CGFloat = 360

    static func maximumRowLength(availableWidth: CGFloat) -> Int {
        max(1, Int((availableWidth - 2 * padding) / cellWidth))
    }

    static func panelSize(layout: LargeTypeLayout, availableWidth: CGFloat, availableHeight: CGFloat) -> CGSize {
        let columns = max(1, layout.rows.map(\.count).max() ?? 1)
        let width = max(minimumWidth, CGFloat(columns) * cellWidth + 2 * padding)
        let height = headerHeight + CGFloat(max(1, layout.rows.count)) * cellHeight + 2 * padding
        return CGSize(width: min(width, availableWidth), height: min(height, availableHeight))
    }
}

struct LargeTypeView: View {
    let label: String
    let layout: LargeTypeLayout

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(label)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(height: LargeTypeMetrics.headerHeight - 8, alignment: .leading)
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                VStack(spacing: 4) {
                                    Text(display(cell))
                                        .font(.system(size: 56, weight: .medium, design: .monospaced))
                                        .foregroundStyle(color(cell.kind))
                                    Text("\(cell.position)")
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                .frame(width: LargeTypeMetrics.cellWidth, height: LargeTypeMetrics.cellHeight - 8)
                            }
                        }
                    }
                }
            }
        }
        .padding(LargeTypeMetrics.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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
