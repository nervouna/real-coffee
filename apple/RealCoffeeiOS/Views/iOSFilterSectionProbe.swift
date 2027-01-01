import SwiftUI
import UIKit

@available(iOS 26.0, *)
struct iOSFilterSectionProbe: UIViewRepresentable {
    let column: iOSFilterBarLayout.Column
    let viewport: CGRect
    let appliedMargins: EdgeInsets
    let measurements: iOSFilterBarMeasurements
    var layout: iOSFilterBarLayout { measurements.layout }

    final class Marker: UIView {
        enum Containers {
            case pending
            case ambiguous
            case ready(UIScrollView, UICollectionView)
        }

        var probe: iOSFilterSectionProbe? {
            didSet { scheduleMeasurement() }
        }
        private(set) var layoutUpdate: UIUpdateLink?
        private var pending = false

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            scheduleMeasurement()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleMeasurement()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            scheduleMeasurement()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleMeasurement()
        }

        private func scheduleMeasurement() {
            guard window != nil, probe != nil else {
                stopWaiting()
                return
            }
            guard !pending else { return }
            pending = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                pending = false
                measure()
            }
        }

        private func waitForLayout() {
            guard layoutUpdate == nil else { return }
            let update = UIUpdateLink(view: self)
            update.addAction(to: .afterCATransactionCommit) { [weak self] link, _ in
                guard let self, layoutUpdate === link else {
                    link.isEnabled = false
                    return
                }
                measure(afterCommit: true)
            }
            layoutUpdate = update
            update.isEnabled = true
        }

        private func stopWaiting() {
            layoutUpdate?.isEnabled = false
            layoutUpdate = nil
        }

        private func measure(afterCommit: Bool = false) {
            guard let probe, let window, probe.layout.column == probe.column,
                  probe.layout.viewport == probe.viewport, probe.viewport.size.width > 0 else {
                stopWaiting()
                return
            }
            switch containers(in: window) {
            case .pending:
                waitForLayout()
            case .ambiguous:
                stopWaiting()
            case .ready(let scroller, let list):
                let native = iOSFilterBarLayout.NativeColumn(
                    width: list.bounds.width, left: list.safeAreaInsets.left, right: list.safeAreaInsets.right
                )
                if !afterCommit, list.dataSource != nil, native != probe.layout.nativeColumn {
                    if layoutUpdate == nil {
                        waitForLayout()
                        list.setNeedsLayout()
                    }
                    return
                }
                publish(probe, native: native, scroller: scroller, list: list)
            }
        }

        private func publish(
            _ probe: iOSFilterSectionProbe, native: iOSFilterBarLayout.NativeColumn,
            scroller: UIScrollView, list: UICollectionView
        ) {
            let frame = scroller.convert(scroller.bounds, to: list)
            let bounds = CGRect(x: frame.minX - list.bounds.minX, y: 0, width: frame.width, height: 0)
            let sample = iOSFilterBarLayout.Measurement(column: probe.column, expanded: true, bounds: bounds)
            let adjusted = scroller.adjustedContentInset
            let card = cardFrame(in: list)
            if list.dataSource != nil {
                guard let card, native.margins(for: card, direction: probe.column.direction) != nil else {
                    waitForLayout()
                    return
                }
            }
            stopWaiting()
            probe.measurements.update { layout in
                layout.measureSection(sample, native: native, cardFrame: card)
                layout.measureContent(
                    adjustedLeft: adjusted.left, adjustedRight: adjusted.right,
                    applied: probe.appliedMargins, in: probe.column
                )
            }
        }

        private func cardFrame(in list: UICollectionView) -> CGRect? {
            let sections = (0..<list.numberOfSections).filter { list.numberOfItems(inSection: $0) > 0 }
            guard sections.count >= 2, let section = sections.last else { return nil }
            let path = IndexPath(item: 0, section: section)
            guard let attributes = list.layoutAttributesForItem(at: path) else { return nil }
            return attributes.frame.offsetBy(dx: -list.bounds.minX, dy: 0)
        }

        func containers(in window: UIWindow) -> Containers {
            var ancestor = superview
            var scroller: UIScrollView?
            while let view = ancestor {
                ancestor = view.superview
                if let list = view as? UICollectionView {
                    guard let scroller, scroller.window === window, list.window === window,
                          list.bounds.width > 0 else { return .pending }
                    return .ready(scroller, list)
                }
                if let scroll = view as? UIScrollView {
                    guard scroll.bounds.width > 0 else { return .pending }
                    if scroller == nil {
                        scroller = scroll
                    } else if scroll.contentSize.width > scroll.bounds.width {
                        return .ambiguous
                    }
                }
            }
            return .pending
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isOpaque = false
        marker.isUserInteractionEnabled = false
        marker.isAccessibilityElement = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        marker.probe = self
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Marker, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ marker: Marker, coordinator: ()) {
        marker.probe = nil
    }
}
