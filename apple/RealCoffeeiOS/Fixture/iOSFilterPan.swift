#if DEBUG
import QuartzCore
import SwiftUI

struct iOSFilterSamples: Equatable {
    private enum Travel: String {
        case unknown, edge, departed, returned, redeparted

        mutating func record(atEdge: Bool) {
            switch (self, atEdge) {
            case (.unknown, true):
                self = .edge
            case (.edge, false):
                self = .departed
            case (.departed, true), (.redeparted, true):
                self = .returned
            case (.returned, false):
                self = .redeparted
            default:
                break
            }
        }
    }

    fileprivate var contact = false
    fileprivate var movedLeft = false
    fileprivate var revealedAfterContact = false
    private var drag = false
    private var before = Travel.unknown
    private var after = Travel.unknown

    mutating func record(tracking: Bool, touches: Int, dragging: Bool, atEdge: Bool) {
        contact = contact || tracking || touches > 0
        drag = drag || dragging
        if contact {
            after.record(atEdge: atEdge)
        } else {
            before.record(atEdge: atEdge)
        }
    }

    fileprivate var hasBaseline: Bool {
        before != .unknown
    }

    var label: String {
        guard hasBaseline else { return "unknown" }
        let dragging = drag ? "seen" : "unknown"
        if contact {
            return "contact seen drag \(dragging) before \(before.rawValue) after \(after.rawValue)"
        }
        return "contact unknown drag \(dragging) unplaced \(before.rawValue)"
    }

    var fingerLabel: String {
        guard hasBaseline, contact else { return "unknown reveal after contact unknown" }
        let travel = movedLeft ? "left" : "unknown"
        let reveal = revealedAfterContact ? "seen" : "unobserved"
        return "\(travel) reveal after contact \(reveal)"
    }
}

@MainActor
@Observable
final class iOSFilterPan: NSObject {
    enum Reading: String {
        case unavailable, armed, recognized
    }

    private(set) var reading = Reading.unavailable
    private(set) var publishedSamples = iOSFilterSamples()
    @ObservationIgnored private(set) var samples = iOSFilterSamples()
    @ObservationIgnored private weak var marker: UIView?
    @ObservationIgnored private weak var recognizer: UIPanGestureRecognizer?
    @ObservationIgnored private var invalidated = false
    @ObservationIgnored private weak var sampleWindow: UIWindow?
    @ObservationIgnored private weak var displayLink: CADisplayLink?
    @ObservationIgnored private var sampleDeadline: ContinuousClock.Instant?
    @ObservationIgnored private var fingerOrigin: CGPoint?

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
            } else if sampleWindow !== view.window {
                stopSampling()
            }
            return
        }
        guard let candidate, candidate.state == .possible else { return }
        marker = view
        recognizer = candidate
        candidate.addTarget(self, action: #selector(changed))
        reading = .armed
        sampleWindow = view.window
        sampleDeadline = .now.advanced(by: .seconds(120))
        if self === iOSFilterMotion.fixture?.pan {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            displayLink = link
            link.add(to: .main, forMode: .common)
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard link === displayLink else {
            link.invalidate()
            return
        }
        guard let recognizer else {
            stopSampling()
            return
        }
        sample(recognizer)
    }

    private func stopSampling() {
        guard sampleDeadline != nil else { return }
        displayLink?.invalidate()
        displayLink = nil
        sampleWindow = nil
        sampleDeadline = nil
        fingerOrigin = nil
        samples = iOSFilterSamples()
        publishSamples()
    }

    private func publishSamples() {
        let snapshot = samples.hasBaseline ? samples : iOSFilterSamples()
        if publishedSamples != snapshot { publishedSamples = snapshot }
    }

    private func boundScroller(at time: ContinuousClock.Instant) -> (UIScrollView, UIWindow)? {
        guard let sampleDeadline else { return nil }
        guard time < sampleDeadline, let window = sampleWindow, let sender = recognizer,
              let marker = marker as? iOSFilterPanAnchor.Marker, marker.observation === self,
              marker.window === window, horizontalPan(above: marker) === sender,
              let scroll = sender.view as? UIScrollView, scroll.window === window
        else {
            stopSampling()
            return nil
        }
        guard isVisible(marker, in: window) else {
            if samples != iOSFilterSamples() { stopSampling() }
            return nil
        }
        return (scroll, window)
    }

    func revealed() {
        guard samples.contact, boundScroller(at: .now) != nil, !samples.revealedAfterContact else { return }
        samples.revealedAfterContact = true
    }

    func sample(
        _ sender: UIPanGestureRecognizer,
        at time: ContinuousClock.Instant = .now,
        touch: @MainActor (UIPanGestureRecognizer, UIWindow) -> (Int, CGPoint?) = { sender, window in
            let count = sender.numberOfTouches
            guard count == 1 else { return (count, nil) }
            return (count, sender.location(ofTouch: 0, in: window))
        }
    ) {
        guard sender === recognizer, let (scroll, window) = boundScroller(at: time) else { return }
        let offset = scroll.contentOffset.x + scroll.adjustedContentInset.left
        let (touches, point) = touch(sender, window)
        guard offset.isFinite, (0...1).contains(touches) else {
            stopSampling()
            return
        }
        let tracking = scroll.isTracking
        let dragging = scroll.isDragging
        let state = sender.state
        samples.record(tracking: tracking, touches: touches, dragging: dragging, atEdge: offset <= 0)
        if !samples.movedLeft {
            samples.movedLeft = movedLeft(touches == 1 ? point : nil, in: window, state: state)
        }
        guard !tracking, touches == 0, !dragging, state != .began, state != .changed else { return }
        publishSamples()
    }

    private func movedLeft(_ point: CGPoint?, in window: UIWindow, state: UIGestureRecognizer.State) -> Bool {
        guard state == .possible || state == .began || state == .changed,
              let point, point.x.isFinite, point.y.isFinite, window.bounds.contains(point)
        else {
            fingerOrigin = nil
            return false
        }
        guard let origin = fingerOrigin else {
            fingerOrigin = point
            return false
        }
        let left = origin.x - point.x
        guard left >= 24, left > abs(origin.y - point.y) else { return false }
        fingerOrigin = nil
        return true
    }

    private func isVisible(_ marker: UIView, in window: UIWindow) -> Bool {
        var area = window.bounds.intersection(marker.convert(marker.bounds, to: window))
        var ancestor: UIView? = marker
        while let view = ancestor {
            guard !view.isHidden, view.alpha > 0.01 else { return false }
            if view.clipsToBounds {
                area = area.intersection(view.convert(view.bounds, to: window))
            }
            if view === window { return !area.isEmpty }
            ancestor = view.superview
        }
        return false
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
        stopSampling()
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
        if state == .ended || state == .failed || state == .cancelled || sender.numberOfTouches != 1 {
            fingerOrigin = nil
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
