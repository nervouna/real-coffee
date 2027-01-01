import SwiftUI

@MainActor
@Observable
final class iOSFilterBarMeasurements {
    private(set) var layout = iOSFilterBarLayout()

    func update(_ change: (inout iOSFilterBarLayout) -> Void) {
        var next = layout
        change(&next)
        if layout != next { layout = next }
    }
}

struct iOSFilterBarLayout: Equatable {
    struct Column: Equatable, Sendable {
        let width: CGFloat
        let leading: CGFloat
        let trailing: CGFloat
        let direction: LayoutDirection
        let sizeClass: UserInterfaceSizeClass?
    }

    struct NativeColumn: Equatable {
        let width: CGFloat
        let left: CGFloat
        let right: CGFloat

        func margins(for card: CGRect, direction: LayoutDirection) -> EdgeInsets? {
            guard card.size.width > 0, card.minX >= left, card.maxX <= width - right else { return nil }
            return iOSFilterBarLayout.horizontalInsets(
                left: card.minX - left, right: width - right - card.maxX, direction: direction
            )
        }
    }

    struct Measurement: Equatable, Sendable {
        let column: Column
        let expanded: Bool
        let bounds: CGRect
    }

    private(set) var column: Column?
    private(set) var sectionPadding = EdgeInsets()
    private(set) var nativeColumn: NativeColumn?
    private(set) var nativeCardMargins: EdgeInsets?
    private(set) var scrollMargins = EdgeInsets()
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
        nativeColumn = nil
        nativeCardMargins = nil
        sectionPadding = EdgeInsets()
        scrollMargins = EdgeInsets()
        card = nil
        scroller = nil
        contentInsets = EdgeInsets()
    }

    mutating func setContentInsets(_ insets: EdgeInsets, in observedColumn: Column) {
        guard observedColumn == column, expanded, insets != contentInsets else { return }
        contentInsets = insets
    }

    mutating func measureSection(_ sample: Measurement, native: NativeColumn? = nil, cardFrame: CGRect? = nil) {
        guard let column, sample.column == column, expanded, sample.expanded,
              sample.bounds.size.width > 0 else { return }
        if let native {
            let changed = native != nativeColumn
            if changed {
                nativeColumn = native
                nativeCardMargins = nil
                scrollMargins = EdgeInsets()
            }
            if let cardFrame, let margins = native.margins(for: cardFrame, direction: column.direction) {
                nativeCardMargins = margins
            }
            if changed, sectionPadding != EdgeInsets() {
                sectionPadding = EdgeInsets()
                return
            }
        }
        let width = native?.width ?? column.width
        let missing = max(0, width - sample.bounds.width)
        let left = min(missing, native?.left ?? missing, max(0, sample.bounds.minX))
        let right = min(missing, native?.right ?? missing, max(0, width - sample.bounds.maxX))
        let gap = Self.horizontalInsets(left: -left, right: -right, direction: column.direction)
        if native == nil {
            sectionPadding = gap
        } else {
            sectionPadding.leading = min(sectionPadding.leading, gap.leading)
            sectionPadding.trailing = min(sectionPadding.trailing, gap.trailing)
        }
    }

    mutating func measureContent(
        adjustedLeft: CGFloat, adjustedRight: CGFloat, applied: EdgeInsets, in source: Column
    ) {
        guard let nativeColumn, source == column, expanded, applied == scrollMargins else { return }
        let required = Self.horizontalInsets(left: nativeColumn.left, right: nativeColumn.right, direction: source.direction)
        let effective = Self.horizontalInsets(left: adjustedLeft, right: adjustedRight, direction: source.direction)
        let inheritedLeading = max(0, effective.leading - applied.leading)
        let inheritedTrailing = max(0, effective.trailing - applied.trailing)
        scrollMargins.leading = max(0, required.leading - inheritedLeading)
        scrollMargins.trailing = max(0, required.trailing - inheritedTrailing)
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
        if let nativeCardMargins { return nativeCardMargins }
        let left = max(0, card.minX - viewport.minX)
        let right = max(0, viewport.maxX - card.maxX)
        return Self.horizontalInsets(left: left, right: right, direction: column.direction)
    }

    private static func horizontalInsets(left: CGFloat, right: CGFloat, direction: LayoutDirection) -> EdgeInsets {
        if direction == .rightToLeft {
            return EdgeInsets(top: 0, leading: right, bottom: 0, trailing: left)
        }
        return EdgeInsets(top: 0, leading: left, bottom: 0, trailing: right)
    }
}
