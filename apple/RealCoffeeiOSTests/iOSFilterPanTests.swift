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
}
#endif
