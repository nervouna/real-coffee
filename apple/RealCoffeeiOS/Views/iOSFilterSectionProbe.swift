import SwiftUI
import UIKit

struct iOSFilterSectionProbe: UIViewRepresentable {
    let column: iOSFilterBarLayout.Column
    @Binding var layout: iOSFilterBarLayout

    final class Marker: UIView {
        var probe: iOSFilterSectionProbe?
        private var pending = false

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

        func scheduleMeasurement() {
            guard window != nil, !pending else { return }
            pending = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                pending = false
                measure()
            }
        }

        private func measure() {
            guard let probe, let window else { return }
            var ancestor = superview
            var scroller: UIScrollView?
            while let view = ancestor {
                ancestor = view.superview
                if let list = view as? UICollectionView {
                    guard let scroller, scroller.window === window, list.window === window,
                          scroller.bounds.width > 0, list.bounds.width > 0 else { return }
                    let frame = scroller.convert(scroller.bounds, to: list)
                    let sample = iOSFilterBarLayout.NativeColumn(
                        width: list.bounds.width, left: list.safeAreaInsets.left, right: list.safeAreaInsets.right
                    )
                    let left = frame.minX - list.bounds.minX
                    let right = list.bounds.maxX - frame.maxX
                    var next = probe.layout
                    next.measureNativeSection(sample, left: left, right: right, in: probe.column)
                    if next != probe.layout { probe.layout = next }
                    return
                }
                if let scroll = view as? UIScrollView {
                    if scroller == nil {
                        scroller = scroll
                    } else if scroll.contentSize.width > scroll.bounds.width {
                        return
                    }
                }
            }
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
        marker.scheduleMeasurement()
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
