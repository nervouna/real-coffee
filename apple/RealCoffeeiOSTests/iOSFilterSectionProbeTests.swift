import SwiftUI
import XCTest
@testable import RealCoffeeiOS

@available(iOS 26.0, *)
final class iOSFilterSectionProbeTests: XCTestCase {
    @MainActor
    private final class Sections: NSObject, UICollectionViewDataSource {
        var count = 1

        func numberOfSections(in collectionView: UICollectionView) -> Int { count }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 1 }

        func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            collectionView.dequeueReusableCell(withReuseIdentifier: "row", for: indexPath)
        }
    }

    @MainActor
    private func waitUntil(_ ready: () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The initial column did not settle", file: #filePath, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor
    private func mount(
        listWidth: CGFloat, scrollWidth: CGFloat, outer: UIScrollView? = nil, sections: Sections? = nil,
        check: @MainActor (iOSFilterBarMeasurements, UICollectionView, UIScrollView, iOSFilterSectionProbe.Marker) async throws -> Void
    ) async throws {
        let scenes = UIApplication.shared.connectedScenes
        let scene = try XCTUnwrap(scenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true }
        let flow = UICollectionViewFlowLayout()
        let frame = CGRect(x: 20, y: 150, width: listWidth, height: 300)
        let list = UICollectionView(frame: frame, collectionViewLayout: flow)
        if let sections {
            flow.sectionInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
            flow.itemSize = CGSize(width: 288, height: 60)
            list.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "row")
            list.dataSource = sections
        }
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: scrollWidth, height: 60))
        scroll.contentSize = CGSize(width: 800, height: 60)
        let marker = iOSFilterSectionProbe.Marker(frame: CGRect(x: 0, y: 0, width: 160, height: 36))
        let state = iOSFilterBarMeasurements()
        let column = iOSFilterBarLayout.Column(
            width: 320, leading: 0, trailing: 0, direction: .leftToRight, sizeClass: .compact
        )
        let viewport = CGRect(x: 0, y: 0, width: 320, height: 0)
        state.update { layout in
            layout.updateColumn(column)
            layout.measure(.init(column: column, expanded: false, bounds: viewport.insetBy(dx: 16, dy: 0)))
            layout.measure(.init(column: column, expanded: true, bounds: viewport))
        }
        marker.probe = iOSFilterSectionProbe(
            column: column, viewport: viewport, appliedMargins: EdgeInsets(), measurements: state
        )
        scroll.addSubview(marker)
        if let outer {
            outer.addSubview(scroll)
            list.addSubview(outer)
        } else {
            list.addSubview(scroll)
        }
        window.addSubview(list)
        window.isHidden = false
        try await waitUntil { marker.layoutUpdate?.isEnabled == true }
        XCTAssertNil(state.layout.nativeColumn)
        try await check(state, list, scroll, marker)
    }

    @MainActor
    func testWaitingColumnUsesTheResultSectionWhenItArrivesAfterTheFilters() async throws {
        let sections = Sections()
        try await mount(listWidth: 320, scrollWidth: 320, sections: sections) { state, list, _, marker in
            let update = try XCTUnwrap(marker.layoutUpdate)
            let original = marker.frame
            XCTAssertEqual(list.numberOfSections, 1)
            XCTAssertNil(state.layout.nativeCardMargins)
            sections.count = 2
            list.reloadData()
            try await waitUntil { state.layout.nativeCardMargins != nil }
            XCTAssertEqual(list.numberOfSections, 2)
            let margins = try XCTUnwrap(state.layout.nativeCardMargins)
            XCTAssertEqual(margins.leading, 16, accuracy: 1)
            XCTAssertEqual(margins.trailing, 16, accuracy: 1)
            XCTAssertEqual(marker.frame, original)
            XCTAssertFalse(update.isEnabled)
            XCTAssertNil(marker.layoutUpdate)
        }
    }

    @MainActor
    func testInitialColumnArrivesWhenOnlyAnAncestorGainsWidth() async throws {
        for missingList in [true, false] {
            try await mount(listWidth: missingList ? 0 : 320, scrollWidth: missingList ? 320 : 0) {
                state, list, scroll, marker in
                let update = try XCTUnwrap(marker.layoutUpdate)
                XCTAssertFalse(update.requiresContinuousUpdates)
                let original = marker.frame
                let window = try XCTUnwrap(marker.window)
                if missingList {
                    list.frame.size.width = 320
                } else {
                    scroll.frame.size.width = 320
                }
                try await waitUntil { state.layout.nativeColumn != nil }
                let measured = try XCTUnwrap(state.layout.nativeColumn)
                XCTAssertEqual(measured.width, 320)
                XCTAssertEqual(measured.left, list.safeAreaInsets.left)
                XCTAssertEqual(measured.right, list.safeAreaInsets.right)
                XCTAssertTrue(marker.window === window)
                XCTAssertEqual(marker.frame, original)
                XCTAssertFalse(update.isEnabled)
                XCTAssertNil(marker.layoutUpdate)
            }
        }
    }

    @MainActor
    func testGeometryCallbacksKeepTheNativeColumnPublishedBetweenThem() async throws {
        try await mount(listWidth: 320, scrollWidth: 0) { state, _, scroll, marker in
            let probe = try XCTUnwrap(marker.probe)
            let sample = iOSFilterBarLayout.Measurement(column: probe.column, expanded: true, bounds: probe.viewport)
            let sectionChanged = { state.update { $0.measure(sample) } }
            let insetsChanged = {
                let insets = EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 6)
                state.update { $0.setContentInsets(insets, in: probe.column) }
            }
            sectionChanged()
            scroll.frame.size.width = 320
            try await waitUntil { state.layout.nativeColumn != nil }
            let native = try XCTUnwrap(state.layout.nativeColumn)
            insetsChanged()
            sectionChanged()
            XCTAssertEqual(probe.layout.nativeColumn, native)
            XCTAssertEqual(state.layout.nativeColumn, native)
            XCTAssertEqual(state.layout.viewport, CGRect(x: 10, y: 0, width: 304, height: 0))
            XCTAssertEqual(probe.layout.viewport, state.layout.viewport)
            XCTAssertEqual(probe.layout.margins?.leading, 6)
            XCTAssertEqual(probe.layout.margins?.trailing, 10)
        }
    }

    @MainActor
    func testWaitingProbeCannotPopulateAReplacementColumnOrViewport() async throws {
        for replaceColumn in [true, false] {
            try await mount(listWidth: 320, scrollWidth: 0) { state, _, scroll, marker in
                let update = try XCTUnwrap(marker.layoutUpdate)
                let column = iOSFilterBarLayout.Column(
                    width: 320, leading: 0, trailing: 0, direction: .leftToRight,
                    sizeClass: replaceColumn ? .regular : .compact
                )
                let viewport = CGRect(x: 0, y: 0, width: replaceColumn ? 320 : 300, height: 0)
                state.update { layout in
                    layout.updateColumn(column)
                    let card = viewport.insetBy(dx: 16, dy: 0)
                    layout.measure(.init(column: column, expanded: false, bounds: card))
                    layout.measure(.init(column: column, expanded: true, bounds: viewport))
                }
                scroll.frame.size.width = 320
                try await waitUntil { !update.isEnabled }
                XCTAssertEqual(state.layout.column, column)
                XCTAssertEqual(state.layout.viewport, viewport)
                XCTAssertNil(state.layout.nativeColumn)
                XCTAssertNil(marker.layoutUpdate)
            }
        }
    }

    @MainActor
    func testZeroWidthWrapperWithContentWaitsForItsFirstLayout() async throws {
        let outer = UIScrollView(frame: CGRect(x: 0, y: 0, width: 0, height: 100))
        outer.contentSize = CGSize(width: 320, height: 100)
        try await mount(listWidth: 320, scrollWidth: 320, outer: outer) { state, list, scroll, marker in
            let update = try XCTUnwrap(marker.layoutUpdate)
            XCTAssertFalse(update.requiresContinuousUpdates)
            XCTAssertEqual(outer.bounds.width, 0)
            let original = marker.frame
            outer.frame.size.width = 320
            try await waitUntil { state.layout.nativeColumn != nil }
            XCTAssertEqual(state.layout.nativeColumn?.width, list.bounds.width)
            XCTAssertTrue(marker.superview === scroll)
            XCTAssertEqual(marker.frame, original)
            XCTAssertFalse(update.isEnabled)
            XCTAssertNil(marker.layoutUpdate)
        }
    }

    @MainActor
    func testAnotherHorizontalScrollerStopsThePendingMeasurement() async throws {
        let outer = UIScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 100))
        try await mount(listWidth: 0, scrollWidth: 320, outer: outer) { state, list, _, marker in
            let update = try XCTUnwrap(marker.layoutUpdate)
            outer.contentSize = CGSize(width: 700, height: 100)
            list.frame.size.width = 320
            try await waitUntil { !update.isEnabled }
            XCTAssertNil(marker.layoutUpdate)
            XCTAssertNil(state.layout.nativeColumn)
            outer.addSubview(marker)
            try await waitUntil { state.layout.nativeColumn != nil }
            XCTAssertEqual(state.layout.nativeColumn?.width, 320)
            XCTAssertNil(marker.layoutUpdate)
        }
    }

    @MainActor
    func testDetachingOrDismantlingAPendingProbeStopsObservation() async throws {
        for dismantle in [false, true] {
            try await mount(listWidth: 320, scrollWidth: 0) { state, _, scroll, marker in
                let update = try XCTUnwrap(marker.layoutUpdate)
                if dismantle {
                    iOSFilterSectionProbe.dismantleUIView(marker, coordinator: ())
                } else {
                    marker.removeFromSuperview()
                }
                XCTAssertNil(marker.layoutUpdate)
                XCTAssertFalse(update.isEnabled)
                scroll.frame.size.width = 320
                await Task.yield()
                XCTAssertNil(state.layout.nativeColumn)
            }
        }
    }
}
