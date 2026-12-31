import SwiftUI

struct iOSFilterBarLayout {
    private var card: CGRect?
    private(set) var viewport: CGRect?

    var expanded: Bool { card != nil }

    static func horizontalBounds(_ frame: CGRect, safeArea: EdgeInsets, direction: LayoutDirection) -> CGRect {
        let left = direction == .rightToLeft ? safeArea.trailing : safeArea.leading
        let width = frame.width - safeArea.leading - safeArea.trailing
        return CGRect(x: frame.minX + left, y: 0, width: width, height: 0)
    }

    mutating func measure(_ frame: CGRect, expanded: Bool) {
        guard expanded == self.expanded, frame.size.width > 0 else { return }
        if expanded {
            viewport = frame
        } else {
            card = frame
        }
    }

    func margins(for direction: LayoutDirection) -> EdgeInsets? {
        guard let card, let viewport else { return nil }
        let left = max(0, card.minX - viewport.minX)
        let right = max(0, viewport.maxX - card.maxX)
        if direction == .rightToLeft {
            return EdgeInsets(top: 0, leading: right, bottom: 0, trailing: left)
        }
        return EdgeInsets(top: 0, leading: left, bottom: 0, trailing: right)
    }
}
