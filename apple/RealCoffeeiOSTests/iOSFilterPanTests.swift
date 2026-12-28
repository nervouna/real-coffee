#if DEBUG
import Testing
import UIKit
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSFilterPanTests {
    private let viewport = CGRect(x: 0, y: 0, width: 320, height: 44)
    private let content = CGRect(x: 0, y: 0, width: 640, height: 44)

    private func horizontalScroller() -> UIScrollView {
        let scroll = UIScrollView(frame: viewport)
        scroll.contentSize = content.size
        return scroll
    }

    private func makeWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes
        let scene = try #require(scenes.compactMap { $0 as? UIWindowScene }.first)
        return UIWindow(windowScene: scene)
    }

    private func fixture() throws -> (UIWindow, UIScrollView, iOSFilterPanAnchor.Marker, iOSFilterPan) {
        let window = try makeWindow()
        let scroll = horizontalScroller()
        window.addSubview(scroll)
        let pan = iOSFilterPan()
        let marker = iOSFilterPanAnchor.Marker(frame: content)
        marker.observation = pan
        scroll.addSubview(marker)
        return (window, scroll, marker, pan)
    }

    @Test
    func onlyTheFinalSectionCanArmItsLaidOutMarker() throws {
        let window = try makeWindow()
        defer { window.isHidden = true }
        let scroll = horizontalScroller()
        window.addSubview(scroll)
        let pan = iOSFilterPan()
        let initial = iOSFilterPanAnchor(observation: pan, sectionMargin: nil)
        if #available(iOS 26.0, *) {
            #expect(initial == nil)
        } else {
            #expect(initial != nil)
        }
        let anchor = try #require(iOSFilterPanAnchor(observation: pan, sectionMargin: 16))
        let marker = iOSFilterPanAnchor.Marker(frame: .zero)
        marker.observation = anchor.observation
        scroll.addSubview(marker)
        #expect(pan.reading == .unavailable)
        #expect(pan.label == "unbound")
        marker.frame = content
        marker.setNeedsLayout()
        marker.layoutIfNeeded()
        #expect(pan.label == "armed")
        pan.record(scroll.panGestureRecognizer, state: .began)
        #expect(pan.label == "recognized")
    }

    @Test
    func losingMarkerHeightDuringTheDragInvalidatesTheReading() throws {
        let (window, scroll, marker, pan) = try fixture()
        defer { window.isHidden = true }
        #expect(pan.reading == .armed)
        marker.frame.size.height = 0
        pan.record(scroll.panGestureRecognizer, state: .changed)
        #expect(pan.reading == .unavailable)
        #expect(pan.label == "invalidated")
    }

    @Test
    func recognizesOnlyTheBoundHorizontalPan() throws {
        let (window, scroll, marker, pan) = try fixture()
        defer { window.isHidden = true }
        #expect(pan.reading == .armed)
        pan.record(horizontalScroller().panGestureRecognizer, state: .began)
        pan.record(scroll.panGestureRecognizer, state: .possible)
        pan.record(scroll.panGestureRecognizer, state: .failed)
        #expect(pan.reading == .armed)
        pan.record(scroll.panGestureRecognizer, state: .began)
        #expect(pan.reading == .recognized)
        pan.record(scroll.panGestureRecognizer, state: .cancelled)
        pan.observe(marker)
        #expect(pan.reading == .recognized)
    }

    @Test
    func detachedAndReattachedMarkersCannotRestoreEvidence() throws {
        let (window, scroll, marker, pan) = try fixture()
        defer { window.isHidden = true }
        #expect(pan.reading == .armed)
        marker.removeFromSuperview()
        #expect(pan.reading == .unavailable)
        #expect(pan.label == "invalidated")
        scroll.addSubview(marker)
        pan.record(scroll.panGestureRecognizer, state: .changed)
        #expect(pan.reading == .unavailable)
    }

    @Test
    func aSecondMarkerInvalidatesEvenRecognizedEvidence() throws {
        let (window, scroll, _, pan) = try fixture()
        defer { window.isHidden = true }
        pan.record(scroll.panGestureRecognizer, state: .changed)
        #expect(pan.reading == .recognized)
        let other = iOSFilterPanAnchor.Marker(frame: content)
        other.observation = pan
        scroll.addSubview(other)
        #expect(pan.reading == .unavailable)
        #expect(pan.label == "invalidated")
    }

    @Test
    func missingVerticalAndAmbiguousAncestorsStayUnavailable() throws {
        let window = try makeWindow()
        defer { window.isHidden = true }
        let pan = iOSFilterPan()
        let marker = iOSFilterPanAnchor.Marker(frame: content)
        marker.observation = pan
        window.addSubview(marker)
        #expect(pan.reading == .unavailable)
        let inner = UIScrollView(frame: viewport)
        inner.contentSize = CGSize(width: 320, height: 880)
        window.addSubview(inner)
        inner.addSubview(marker)
        #expect(pan.reading == .unavailable)
        let outer = horizontalScroller()
        window.addSubview(outer)
        outer.addSubview(inner)
        inner.contentSize = content.size
        pan.observe(marker)
        #expect(pan.reading == .unavailable)
    }

    @Test
    func noSampleOrNoObservedContactCannotEstablishAMissedTouch() {
        var samples = iOSFilterSamples()
        #expect(samples.label == "unknown")
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        #expect(samples.label == "contact unknown drag unknown unplaced edge")
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: false)
        #expect(samples.label == "contact unknown drag unknown unplaced departed")
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        #expect(samples.label == "contact unknown drag unknown unplaced returned")
    }

    @Test
    func trackingCanObserveContactWithoutRecognitionOrTravel() {
        var samples = iOSFilterSamples()
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        samples.record(tracking: true, touches: 0, dragging: false, atEdge: true)
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        #expect(samples.label == "contact seen drag unknown before edge after edge")
    }

    @Test
    func nativeTravelAndReturnDoNotRequireSwiftUIPhases() {
        var samples = iOSFilterSamples()
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        samples.record(tracking: false, touches: 1, dragging: false, atEdge: true)
        samples.record(tracking: false, touches: 1, dragging: true, atEdge: false)
        #expect(samples.label == "contact seen drag seen before edge after departed")
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        #expect(samples.label == "contact seen drag seen before edge after returned")
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: false)
        #expect(samples.label == "contact seen drag seen before edge after redeparted")
    }

    @Test
    func anExcursionBeforeContactCannotCountAsLaterTravel() {
        var samples = iOSFilterSamples()
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: false)
        samples.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        samples.record(tracking: true, touches: 1, dragging: false, atEdge: true)
        #expect(samples.label == "contact seen drag unknown before returned after edge")

        var late = iOSFilterSamples()
        late.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        late.record(tracking: false, touches: 0, dragging: false, atEdge: false)
        late.record(tracking: false, touches: 1, dragging: true, atEdge: false)
        #expect(late.label == "contact seen drag seen before departed after unknown")
    }

    @Test
    func incompleteBaselineAndDragWithoutTouchRemainIndependent() {
        var late = iOSFilterSamples()
        late.record(tracking: true, touches: 1, dragging: false, atEdge: true)
        late.record(tracking: true, touches: 1, dragging: true, atEdge: false)
        #expect(late.label == "unknown")

        var drag = iOSFilterSamples()
        drag.record(tracking: false, touches: 0, dragging: false, atEdge: true)
        drag.record(tracking: false, touches: 0, dragging: true, atEdge: false)
        #expect(drag.label == "contact unknown drag seen unplaced departed")
    }

    @Test
    func samplesRequireTheBoundVisibleScrollerAndNormalizeTheInset() throws {
        let (window, scroll, marker, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.contentInset.left = 12
        scroll.contentOffset.x = -12
        pan.sample(horizontalScroller().panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced edge")
        scroll.contentOffset.x = -6
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced departed")
        marker.isHidden = true
        pan.sample(scroll.panGestureRecognizer)
        marker.isHidden = false
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
        #expect(pan.label == "armed")
    }

    @Test
    func detachingOrRebindingCannotRestoreSamplesFromTheOldWindow() throws {
        let (window, scroll, marker, pan) = try fixture()
        let other = try makeWindow()
        defer {
            window.isHidden = true
            other.isHidden = true
        }
        window.isHidden = false
        other.isHidden = false
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced edge")
        other.addSubview(scroll)
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
        marker.removeFromSuperview()
        scroll.addSubview(marker)
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
    }

    @Test
    func expiredSamplingCannotResumeOrInvalidateThePanObserver() throws {
        let (window, scroll, _, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced edge")
        pan.sample(scroll.panGestureRecognizer, at: .now.advanced(by: .seconds(181)))
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
        pan.record(scroll.panGestureRecognizer, state: .began)
        #expect(pan.label == "recognized")
    }

    @Test
    func losingTheMarkerOwnerInvalidatesOnlyTheNativeSamples() throws {
        let (window, scroll, marker, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced edge")
        marker.observation = nil
        pan.sample(scroll.panGestureRecognizer)
        marker.observation = pan
        pan.sample(scroll.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
        #expect(pan.label == "armed")
    }

    @Test
    func aNewHorizontalAncestorInvalidatesTheAlreadySampledScroller() throws {
        let window = try makeWindow()
        defer { window.isHidden = true }
        let outer = UIScrollView(frame: viewport)
        let inner = horizontalScroller()
        inner.contentInsetAdjustmentBehavior = .never
        let pan = iOSFilterPan()
        let marker = iOSFilterPanAnchor.Marker(frame: content)
        marker.observation = pan
        window.addSubview(outer)
        outer.addSubview(inner)
        inner.addSubview(marker)
        window.isHidden = false
        pan.sample(inner.panGestureRecognizer)
        #expect(pan.samples.label == "contact unknown drag unknown unplaced edge")
        outer.contentSize = content.size
        pan.sample(inner.panGestureRecognizer)
        outer.contentSize = viewport.size
        pan.sample(inner.panGestureRecognizer)
        #expect(pan.samples.label == "unknown")
    }
}
#endif
