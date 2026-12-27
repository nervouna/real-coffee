#if DEBUG
import SwiftUI

@MainActor
@Observable
final class iOSFilterPan: NSObject {
    enum Reading: String {
        case unavailable, armed, recognized
    }

    private(set) var reading = Reading.unavailable
    @ObservationIgnored private weak var marker: UIView?
    @ObservationIgnored private weak var recognizer: UIPanGestureRecognizer?
    @ObservationIgnored private var invalidated = false

    var label: String {
        guard reading == .unavailable else { return reading.rawValue }
        return invalidated ? "invalidated" : "unbound"
    }

    func observe(_ view: UIView) {
        guard !invalidated else { return }
        let candidate = horizontalPan(above: view)
        if reading != .unavailable {
            if marker !== view || candidate == nil || candidate !== recognizer {
                invalidate()
            }
            return
        }
        guard let candidate, candidate.state == .possible else { return }
        marker = view
        recognizer = candidate
        candidate.addTarget(self, action: #selector(changed))
        reading = .armed
    }

    private func horizontalPan(above view: UIView) -> UIPanGestureRecognizer? {
        guard view.window != nil, view.bounds.height > 0 else { return nil }
        var ancestor = view.superview
        var scroll: UIScrollView?
        while let current = ancestor {
            ancestor = current.superview
            guard let candidate = current as? UIScrollView else { continue }
            if scroll == nil {
                scroll = candidate
            } else if candidate.contentSize.width > candidate.bounds.width {
                return nil
            }
        }
        guard let scroll, !(scroll is UICollectionView), !(scroll is UITableView),
              scroll.bounds.width > 0, scroll.bounds.height > 0,
              scroll.contentSize.width > scroll.bounds.width,
              view.bounds.width > scroll.bounds.width,
              scroll.isScrollEnabled, scroll.panGestureRecognizer.isEnabled,
              scroll.panGestureRecognizer.view === scroll
        else { return nil }
        return scroll.panGestureRecognizer
    }

    func detach(_ view: UIView) {
        if marker === view {
            invalidate()
        }
    }

    private func invalidate() {
        recognizer?.removeTarget(self, action: #selector(changed))
        recognizer = nil
        marker = nil
        invalidated = true
        reading = .unavailable
    }

    @objc private func changed(_ sender: UIPanGestureRecognizer) {
        record(sender, state: sender.state)
    }

    func record(_ sender: UIPanGestureRecognizer, state: UIGestureRecognizer.State) {
        guard sender === recognizer else { return }
        guard let marker, horizontalPan(above: marker) === sender else {
            invalidate()
            return
        }
        if reading == .armed, state == .began || state == .changed || state == .ended {
            reading = .recognized
        }
    }
}

struct iOSFilterPanAnchor: UIViewRepresentable {
    let observation: iOSFilterPan

    init?(observation: iOSFilterPan, sectionMargin: CGFloat?) {
        if #available(iOS 26.0, *), sectionMargin == nil { return nil }
        self.observation = observation
    }

    final class Marker: UIView {
        weak var observation: iOSFilterPan?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            observation?.observe(self)
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            observation?.observe(self)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            observation?.observe(self)
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.observation = observation
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {
        observation.observe(marker)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Marker, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite
        else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ marker: Marker, coordinator: ()) {
        marker.observation?.detach(marker)
        marker.observation = nil
    }
}
#endif
