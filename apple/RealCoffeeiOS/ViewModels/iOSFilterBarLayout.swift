import SwiftUI

struct iOSFilterBarLayout {
    struct Column: Equatable, Sendable {
        let width: CGFloat
        let leading: CGFloat
        let trailing: CGFloat
        let direction: LayoutDirection
        let sizeClass: UserInterfaceSizeClass?
    }

    struct Measurement: Equatable, Sendable {
        let column: Column
        let expanded: Bool
        let bounds: CGRect
    }

    private(set) var column: Column?
    private var card: CGRect?
    private var scroller: CGRect?
    private var contentInsets = EdgeInsets()

    var expanded: Bool { card != nil }

    var viewport: CGRect? {
        guard let column, let scroller else { return nil }
        return Self.horizontalBounds(scroller, safeArea: contentInsets, direction: column.direction)
    }

    static func horizontalBounds(_ frame: CGRect, safeArea: EdgeInsets, direction: LayoutDirection) -> CGRect {
        let left = direction == .rightToLeft ? safeArea.trailing : safeArea.leading
        let width = frame.width - safeArea.leading - safeArea.trailing
        return CGRect(x: frame.minX + left, y: 0, width: width, height: 0)
    }

    mutating func invalidateIfNeeded(sizeClass: UserInterfaceSizeClass?, direction: LayoutDirection) {
        guard let column, column.sizeClass != sizeClass || column.direction != direction else { return }
        self = iOSFilterBarLayout()
    }

    mutating func updateColumn(_ next: Column) {
        guard next != column else { return }
        column = next
        card = nil
        scroller = nil
        contentInsets = EdgeInsets()
    }

    mutating func setContentInsets(_ insets: EdgeInsets, in observedColumn: Column) {
        guard observedColumn == column, expanded, insets != contentInsets else { return }
        contentInsets = insets
    }

    mutating func measure(_ sample: Measurement) {
        guard sample.column == column, sample.expanded == expanded, sample.bounds.size.width > 0 else { return }
        if expanded {
            scroller = sample.bounds
        } else {
            card = sample.bounds
        }
    }

    var margins: EdgeInsets? {
        guard let column, let card, let viewport else { return nil }
        let left = max(0, card.minX - viewport.minX)
        let right = max(0, viewport.maxX - card.maxX)
        if column.direction == .rightToLeft {
            return EdgeInsets(top: 0, leading: right, bottom: 0, trailing: left)
        }
        return EdgeInsets(top: 0, leading: left, bottom: 0, trailing: right)
    }
}
