import RealCoffeeKit
import SwiftUI

struct iOSLargeTypeView: View {
    let value: LargeTypeValue
    let onDone: () -> Void

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView(.vertical) {
                    iOSLargeTypeGrid(value: value.value, width: proxy.size.width)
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
}

struct iOSLargeTypeGrid: View {
    let value: String
    let width: CGFloat
    @ScaledMetric(relativeTo: .body) private var cellWidth = iOSLayout.largeTypeCellWidth
    @ScaledMetric(relativeTo: .body) private var cellHeight = iOSLayout.largeTypeCellHeight

    var body: some View {
        let available = width - 2 * iOSLayout.largeTypeInset
        let layout = LargeTypeLayout(value: value, maximumRowLength: Int(available / cellWidth))
        VStack(alignment: .leading, spacing: iOSLayout.controlGap) {
            ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: .zero) {
                    ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                        VStack(spacing: iOSLayout.labelGap) {
                            Text(display(cell))
                                .font(.system(size: cellWidth, weight: .medium, design: .monospaced))
                                .foregroundStyle(color(cell.kind))
                            Text("\(cell.position)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        .frame(width: cellWidth, height: cellHeight)
                    }
                }
            }
        }
        .padding(iOSLayout.largeTypeInset)
        .frame(maxWidth: .infinity, alignment: .leading)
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
