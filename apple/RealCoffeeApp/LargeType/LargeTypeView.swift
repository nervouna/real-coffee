import AppKit
import RealCoffeeKit
import SwiftUI

enum LargeTypeMetrics {
    static let cellWidth: CGFloat = 56
    static let cellHeight: CGFloat = 104
    static let padding: CGFloat = 32
    static let headerHeight: CGFloat = 68
    static let minimumWidth: CGFloat = 420
    static let groupSpacing: CGFloat = 20

    static func maximumRowLength(availableWidth: CGFloat) -> Int {
        max(1, Int((availableWidth - 2 * padding) / cellWidth))
    }

    static func panelSize(
        layout: LargeTypeLayout,
        availableWidth: CGFloat,
        availableHeight: CGFloat,
        multipleFields: Bool = false,
        grouped: Bool = false
    ) -> CGSize {
        let columns = multipleFields ? 16 : max(1, layout.rows.first?.count ?? 1)
        let rows = multipleFields ? 2 : max(1, layout.rows.count)
        let gap = grouped && !multipleFields ? groupSpacing : 0
        let width = max(minimumWidth, CGFloat(columns) * cellWidth + gap + 2 * padding)
        let height = headerHeight + CGFloat(rows) * cellHeight + 2 * padding
        return CGSize(width: min(width, availableWidth), height: min(height, availableHeight))
    }
}

struct LargeTypeGrid {
    let layout: LargeTypeLayout
    let breakAfter: Int?

    init(value: String, isTotp: Bool, width: CGFloat) {
        var columns = LargeTypeMetrics.maximumRowLength(availableWidth: width)
        if isTotp {
            let half = value.count / 2
            breakAfter = half
            let groupedWidth = CGFloat(value.count) * LargeTypeMetrics.cellWidth + LargeTypeMetrics.groupSpacing
            if groupedWidth > width - 2 * LargeTypeMetrics.padding {
                columns = min(columns, half)
            }
        } else {
            breakAfter = nil
        }
        layout = LargeTypeLayout(value: value, maximumRowLength: columns)
    }
}

struct LargeTypeView: View {
    let store: VaultStore
    let model: VaultSplitViewModel
    let presentationId: UUID
    let width: CGFloat
    let now: @MainActor () -> UInt64

    var body: some View {
        if let page = model.largeTypePage(store: store), page.presentationId == presentationId {
            if page.isTotp {
                let second = Date.now.timeIntervalSince1970.rounded(.down)
                TimelineView(.periodic(from: Date(timeIntervalSince1970: second), by: 1)) { _ in
                    content(for: page)
                }
            } else {
                content(for: page)
            }
        }
    }

    @ViewBuilder
    private func content(for page: VaultSplitViewModel.LargeTypePage) -> some View {
        if let content = model.largeTypeContent(on: page, store: store, timestampSecs: now()) {
            let grid = LargeTypeGrid(value: content.field.value, isTotp: page.isTotp, width: width)
            VStack(spacing: 12) {
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: content.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(verbatim: content.field.label)
                            .font(.title2.weight(.semibold))
                    }
                    .lineLimit(1)
                    .truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let seconds = content.remainingSeconds {
                        Text("\(seconds)s")
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(seconds <= 5 ? Color.red : Color.secondary)
                            .accessibilityLabel("\(seconds) seconds remaining")
                    }
                    if page.count > 1 {
                        navigation(page)
                    }
                }
                .frame(height: LargeTypeMetrics.headerHeight - 12)
                characters(grid)
                    .id(page)
            }
            .padding(LargeTypeMetrics.padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func navigation(_ page: VaultSplitViewModel.LargeTypePage) -> some View {
        HStack(spacing: 10) {
            LargeTypeArrow(forward: false) {
                model.cycleLargeType(from: page, forward: false, store: store)
            }
            Text("\(page.index + 1) / \(page.count)")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Field \(page.index + 1) of \(page.count)")
            LargeTypeArrow(forward: true) {
                model.cycleLargeType(from: page, forward: true, store: store)
            }
        }
        .fixedSize()
        .id(page)
    }

    private func characters(_ grid: LargeTypeGrid) -> some View {
        GeometryReader { space in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(grid.layout.rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 0) {
                            ForEach(row, id: \.position) { cell in
                                if grid.breakAfter == cell.position - 1, row.first?.position == 1 {
                                    Color.clear.frame(width: LargeTypeMetrics.groupSpacing)
                                }
                                character(cell)
                            }
                        }
                    }
                }
                .frame(minWidth: space.size.width, minHeight: space.size.height)
            }
        }
    }

    private func character(_ cell: LargeTypeCell) -> some View {
        VStack(spacing: 4) {
            Text(cell.kind == .whitespace ? "\u{2423}" : String(cell.character))
                .font(.system(size: 56, weight: .medium, design: .monospaced))
                .foregroundStyle(color(cell.kind))
            Text("\(cell.position)")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .frame(width: LargeTypeMetrics.cellWidth, height: LargeTypeMetrics.cellHeight - 8)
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

private struct LargeTypeArrow: NSViewRepresentable {
    let forward: Bool
    let action: @MainActor () -> Void

    @MainActor
    final class Coordinator: NSObject {
        let action: @MainActor () -> Void

        init(action: @escaping @MainActor () -> Void) {
            self.action = action
        }

        @objc func moveLargeTypeField(_ sender: NSButton) {
            action()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            title: "", target: context.coordinator, action: #selector(Coordinator.moveLargeTypeField(_:))
        )
        button.bezelStyle = .circular
        button.imagePosition = .imageOnly
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let label = forward ? "Next field" : "Previous field"
        let symbol = forward ? "chevron.right" : "chevron.left"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    static func dismantleNSView(_ button: NSButton, coordinator: Coordinator) {
        button.action = nil
        button.target = nil
    }
}
