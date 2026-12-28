#if DEBUG
import Observation
import os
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

    private func fixture(
        pan: iOSFilterPan = iOSFilterPan(),
        scroller: UIScrollView? = nil
    ) throws -> (UIWindow, UIScrollView, iOSFilterPanAnchor.Marker, iOSFilterPan) {
        let window = try makeWindow()
        let scroll = scroller ?? horizontalScroller()
        window.addSubview(scroll)
        let marker = iOSFilterPanAnchor.Marker(frame: content)
        marker.observation = pan
        scroll.addSubview(marker)
        return (window, scroll, marker, pan)
    }

    private func trackLabel(_ motion: iOSFilterMotion) -> () -> Bool {
        let changed = OSAllocatedUnfairLock(initialState: false)
        _ = withObservationTracking {
            motion.accessibilityLabel
        } onChange: {
            changed.withLock { $0 = true }
        }
        return { changed.withLock { $0 } }
    }

    @Test
    func recognizedPanPublishesAccumulatedSamplesOnlyAfterRelease() throws {
        final class Scroller: UIScrollView {
            var trackingTouch = false
            var draggingContent = false
            override var isTracking: Bool { trackingTouch }
            override var isDragging: Bool { draggingContent }
        }

        let motion = iOSFilterMotion()
        let scroll = Scroller(frame: viewport)
        scroll.contentSize = content.size
        scroll.contentInsetAdjustmentBehavior = .never
        let (window, _, _, pan) = try fixture(pan: motion.pan, scroller: scroll)
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        let initial = trackLabel(motion)
        pan.sample(sender)
        #expect(initial())
        let baseline = "native contact unknown drag unknown unplaced edge finger unknown reveal after contact unknown"
        #expect(motion.accessibilityLabel == "Filter motion unknown reveal unobserved pan armed \(baseline)")

        let beforeRecognition = trackLabel(motion)
        scroll.trackingTouch = true
        pan.sample(sender)
        pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
        scroll.contentOffset.x = 80
        pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
        #expect(!beforeRecognition())
        #expect(motion.accessibilityLabel.hasSuffix(baseline))
        pan.record(sender, state: .began)
        #expect(beforeRecognition())
        #expect(motion.accessibilityLabel == "Filter motion unknown reveal unobserved pan recognized \(baseline)")

        let reveal = trackLabel(motion)
        motion.revealed()
        #expect(reveal())
        #expect(motion.accessibilityLabel == "Filter motion unknown reveal unplaced pan recognized \(baseline)")
        let duringDrag = trackLabel(motion)
        scroll.trackingTouch = false
        scroll.draggingContent = true
        pan.sample(sender)
        scroll.contentOffset.x = 0
        pan.sample(sender)
        #expect(!duringDrag())
        #expect(motion.accessibilityLabel.hasSuffix(baseline))
        pan.record(sender, state: .ended)
        scroll.draggingContent = false
        pan.sample(sender)
        #expect(duringDrag())
        #expect(motion.accessibilityLabel.hasSuffix(
            "native contact seen drag seen before edge after returned finger left reveal after contact seen"
        ))
        let idle = trackLabel(motion)
        pan.sample(sender)
        #expect(!idle())
    }

    @Test
    func contactWithoutAPanPublishesOnTheNextIdleSample() throws {
        let motion = iOSFilterMotion()
        let (window, scroll, _, pan) = try fixture(pan: motion.pan)
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        pan.sample(sender)
        motion.revealed()
        let baseline = motion.accessibilityLabel
        let changed = trackLabel(motion)
        pan.sample(sender)
        pan.sample(sender) { _, _ in (1, nil) }
        #expect(!changed())
        #expect(motion.accessibilityLabel == baseline)
        pan.sample(sender)
        #expect(changed())
        #expect(motion.accessibilityLabel == "Filter motion unknown reveal unplaced pan armed "
            + "native contact seen drag unknown before edge after edge finger unknown reveal after contact unobserved")
        let laterReveal = trackLabel(motion)
        pan.revealed()
        pan.sample(sender)
        #expect(laterReveal())
        #expect(motion.accessibilityLabel.hasSuffix("finger unknown reveal after contact seen"))
    }

    @Test
    func missingBaselineKeepsUnreportableSamplesPrivate() throws {
        let motion = iOSFilterMotion()
        let (window, scroll, _, pan) = try fixture(pan: motion.pan)
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        let changed = trackLabel(motion)
        pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
        pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
        pan.revealed()
        pan.sample(sender)
        #expect(!changed())
        #expect(motion.accessibilityLabel.hasSuffix("native unknown finger unknown reveal after contact unknown"))
    }

    @Test
    func invalidationRevokesPublishedAndPendingSamplesTogether() throws {
        enum Invalidation: CaseIterable {
            case detached, replaced, expired
        }
        for invalidation in Invalidation.allCases {
            let motion = iOSFilterMotion()
            let (window, scroll, marker, pan) = try fixture(pan: motion.pan)
            defer { window.isHidden = true }
            window.isHidden = false
            let sender = scroll.panGestureRecognizer
            pan.sample(sender)
            pan.sample(sender) { _, _ in (1, nil) }
            pan.sample(sender)
            #expect(motion.accessibilityLabel.contains("native contact seen"))
            let changed = trackLabel(motion)
            pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
            pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
            pan.revealed()
            #expect(pan.samples.fingerLabel == "left reveal after contact seen")
            #expect(!changed())
            switch invalidation {
            case .detached:
                marker.removeFromSuperview()
            case .replaced:
                let replacement = iOSFilterPanAnchor.Marker(frame: content)
                replacement.observation = pan
                scroll.addSubview(replacement)
            case .expired:
                pan.sample(sender, at: .now.advanced(by: .seconds(181)))
            }
            #expect(changed())
            #expect(pan.samples == iOSFilterSamples())
            #expect(motion.accessibilityLabel.hasSuffix("native unknown finger unknown reveal after contact unknown"))
            let revoked = trackLabel(motion)
            pan.sample(sender)
            pan.revealed()
            #expect(!revoked())
            #expect(pan.samples == iOSFilterSamples())
        }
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
    func onlySubstantialLeftwardWindowTravelCountsWhileTheContentScrolls() throws {
        let (window, scroll, _, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        scroll.contentInsetAdjustmentBehavior = .never
        let sender = scroll.panGestureRecognizer
        pan.sample(sender)
        #expect(pan.samples.fingerLabel == "unknown reveal after contact unknown")
        let offsets: [CGFloat] = [0, 80, 0]
        for offset in offsets {
            scroll.contentOffset.x = offset
            pan.sample(sender) { recognizer, target in
                #expect(recognizer === sender)
                #expect(target === window)
                return (1, CGPoint(x: 200, y: 20))
            }
            #expect(pan.samples.fingerLabel == "unknown reveal after contact unobserved")
        }
        for point in [CGPoint(x: 240, y: 20), CGPoint(x: 176, y: 80), CGPoint(x: 177, y: 20)] {
            pan.sample(sender) { _, _ in (1, point) }
            #expect(pan.samples.fingerLabel == "unknown reveal after contact unobserved")
        }
        pan.sample(sender) { _, _ in (1, CGPoint(x: 176, y: 22)) }
        pan.sample(sender)
        #expect(pan.samples.fingerLabel == "left reveal after contact unobserved")
        #expect(pan.samples.label == "contact seen drag unknown before edge after returned")
        #expect(pan.label == "armed")
    }

    @Test
    func fingerTravelCannotSpanALiftOrAnInvalidLocation() throws {
        let (window, scroll, _, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        pan.sample(sender)
        let missing: [(Int, CGPoint?)] = [
            (0, nil), (1, nil), (1, CGPoint(x: CGFloat.nan, y: 20)),
            (1, CGPoint(x: 100, y: CGFloat.infinity)), (1, CGPoint(x: -10, y: 20))
        ]
        for sample in missing {
            pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
            pan.sample(sender) { _, _ in sample }
            pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
            #expect(pan.samples.fingerLabel == "unknown reveal after contact unobserved")
            pan.sample(sender)
        }
        #expect(pan.samples.label == "contact seen drag unknown before edge after edge")
    }

    @Test
    func terminalOrTouchlessCallbacksBetweenFramesDiscardTheFingerOrigin() throws {
        let (window, scroll, _, pan) = try fixture()
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        pan.sample(sender)
        let states: [UIGestureRecognizer.State] = [.ended, .cancelled, .failed, .changed]
        for state in states {
            pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
            pan.record(sender, state: state)
            pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
            #expect(pan.samples.fingerLabel == "unknown reveal after contact unobserved")
            pan.sample(sender)
        }
        #expect(pan.label == "recognized")
    }

    @Test
    func revealOrderingUsesNativeContactEvenWithoutMovementOrSwiftUIPhases() throws {
        let motion = iOSFilterMotion()
        let (window, scroll, _, pan) = try fixture(pan: motion.pan)
        defer { window.isHidden = true }
        window.isHidden = false
        let sender = scroll.panGestureRecognizer
        pan.sample(sender)
        motion.revealed()
        #expect(pan.samples.fingerLabel == "unknown reveal after contact unknown")
        pan.sample(sender) { _, _ in (1, nil) }
        pan.sample(sender)
        #expect(pan.samples.fingerLabel == "unknown reveal after contact unobserved")
        motion.revealed()
        #expect(pan.samples.fingerLabel == "unknown reveal after contact seen")
        #expect(motion.label == "Filter motion unknown reveal unplaced")
    }

    @Test
    func invalidationDiscardsTravelAndRevealWithoutChangingSwiftUIEvidence() throws {
        enum Invalidation: CaseIterable {
            case expired, multipleTouches, detached, lostOwner
        }
        for invalidation in Invalidation.allCases {
            let motion = iOSFilterMotion()
            let (window, scroll, marker, pan) = try fixture(pan: motion.pan)
            defer { window.isHidden = true }
            window.isHidden = false
            let sender = scroll.panGestureRecognizer
            pan.sample(sender)
            pan.sample(sender) { _, _ in (1, CGPoint(x: 200, y: 20)) }
            pan.sample(sender) { _, _ in (1, CGPoint(x: 100, y: 20)) }
            motion.revealed()
            #expect(pan.samples.fingerLabel == "left reveal after contact seen")
            switch invalidation {
            case .expired: pan.sample(sender, at: .now.advanced(by: .seconds(181)))
            case .multipleTouches: pan.sample(sender) { _, _ in (2, nil) }
            case .detached: marker.removeFromSuperview()
            case .lostOwner: marker.observation = nil
            }
            pan.sample(sender)
            motion.revealed()
            #expect(pan.samples.fingerLabel == "unknown reveal after contact unknown")
            #expect(motion.label == "Filter motion unknown reveal unplaced")
        }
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
