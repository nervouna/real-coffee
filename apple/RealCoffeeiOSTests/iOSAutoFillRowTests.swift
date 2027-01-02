import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSAutoFillRowTests: XCTestCase {
    @MainActor
    func testAutoFillRows() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.example",
            email: "alice@example.com",
            masterPassword: "MasterPassword!2026"
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let (response, continuation) = AsyncStream<Bool>.makeStream()
        defer { continuation.finish() }
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: {
                for await value in response {
                    return value
                }
                return false
            },
            requestTurnOn: { true },
            openCredentialSettings: {}
        )
        let form = try await showSettings(window, harness, helper)
        XCTAssertTrue(helper.isRefreshing)
        XCTAssertFalse(helper.hasCheckedStatus)
        try measure(form, state: "checking", rows: 4)

        continuation.yield(true)
        try await settle(window)
        XCTAssertTrue(helper.hasCheckedStatus)
        XCTAssertTrue(helper.isEnabled)
        try measure(form, state: "enabled", rows: 3, capture: true)

        continuation.yield(false)
        await helper.refreshStatus()
        try await settle(window)
        XCTAssertFalse(helper.isEnabled)
        XCTAssertTrue(helper.canRequestTurnOn)
        try measure(form, state: "disabled", rows: 4, capture: true)

        let unavailable = AutoFillSettingsHelper(
            fetchIsEnabled: { false },
            requestTurnOn: nil,
            openCredentialSettings: {}
        )
        let secondForm = try await showSettings(window, harness, unavailable)
        XCTAssertTrue(unavailable.hasCheckedStatus)
        XCTAssertFalse(unavailable.isEnabled)
        XCTAssertFalse(unavailable.canRequestTurnOn)
        try measure(secondForm, state: "unavailable", rows: 3)
    }

    @MainActor
    private func showSettings(
        _ window: UIWindow,
        _ harness: iOSTestStoreHarness,
        _ helper: AutoFillSettingsHelper
    ) async throws -> UICollectionView {
        let settings = iOSSettingsView(
            store: harness.store,
            splitViewModel: VaultSplitViewModel(userDefaults: harness.userDefaults),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: harness.store, userDefaults: harness.userDefaults),
            clipboardBanner: ClipboardBannerController(),
            autoFillHelper: helper,
            initialPage: .autoFill
        )
        window.rootViewController = UIHostingController(rootView: settings)
        window.isHidden = false
        try await settle(window)
        let form = try XCTUnwrap(collection(in: window))
        let top = -form.adjustedContentInset.top
        XCTAssertEqual(form.contentOffset.y, top, accuracy: 1)
        let bottom = form.contentSize.height - form.bounds.height + form.adjustedContentInset.bottom
        if bottom > top {
            form.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            try await settle(window)
            XCTAssertGreaterThan(form.contentOffset.y, top)
        }
        return form
    }

    @MainActor
    private func collection(in view: UIView) -> UICollectionView? {
        guard !view.isHidden, view.alpha > 0 else { return nil }
        if let list = view as? UICollectionView, list.bounds.height > 300 { return list }
        for child in view.subviews.reversed() {
            if let list = collection(in: child) { return list }
        }
        return nil
    }

    @MainActor
    private func settle(_ window: UIWindow) async throws {
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()
    }

    @MainActor
    private func measure(_ form: UICollectionView, state: String, rows: Int, capture: Bool = false) throws {
        let sections = (0..<form.numberOfSections).filter { form.numberOfItems(inSection: $0) > 0 }
        XCTAssertEqual(sections.count, 1)
        let section = try XCTUnwrap(sections.first)
        let count = form.numberOfItems(inSection: section)
        let frames = try (0..<count).map { item in
            let path = IndexPath(item: item, section: section)
            return try XCTUnwrap(form.cellForItem(at: path)).frame
        }
        let heights = frames.map { Int($0.height.rounded()) }
        let gaps = zip(frames, frames.dropFirst()).map { Int(($1.minY - $0.maxY).rounded()) }
        print("AutoFill \(state) heights=\(heights) gaps=\(gaps)")
        let last = try XCTUnwrap(frames.last)
        if capture {
            let rect = frames.reduce(CGRect.null) { $0.union($1) }
            XCTAssertTrue(form.bounds.contains(rect))
            let image = UIGraphicsImageRenderer(bounds: rect).image { _ in
                XCTAssertTrue(form.drawHierarchy(in: form.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            attachment.name = "autofill-\(state)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        XCTAssertEqual(count, rows)
        XCTAssertGreaterThanOrEqual(last.height, 44)
        for frame in frames {
            XCTAssertEqual(frame.height, last.height, accuracy: 1)
            XCTAssertEqual(frame.minX, last.minX, accuracy: 1)
            XCTAssertEqual(frame.maxX, last.maxX, accuracy: 1)
        }
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            XCTAssertEqual(upper.maxY, lower.minY, accuracy: 1)
        }
    }
}

extension iOSAutoFillRowTests {
    @MainActor
    func testSettingsRowsAndStatusSummaryAtNarrowWidthAndLargerText() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.storedLastSyncAtMs = 1_765_000_000_000
        _ = try await harness.store.signIn(
            baseUrl: "https://vault.invalid", email: "a@example.invalid", masterPassword: UUID().uuidString
        )
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let cases: [(iOSSettingsView.Page?, [Int])] = [
            (nil, [5, 1, 1]), (.account, [7]), (.security, [3]), (.vault, [2]), (.clipboard, [3]), (.autoFill, [4]),
        ]
        var normalSummary: CGFloat?
        for size in [UIContentSizeCategory.large, .accessibilityLarge] {
            window.traitOverrides.preferredContentSizeCategory = size
            for (page, expected) in cases {
                let helper = AutoFillSettingsHelper(
                    fetchIsEnabled: { false }, requestTurnOn: { false }, openCredentialSettings: {}
                )
                let content = iOSSettingsView(
                    store: harness.store, splitViewModel: VaultSplitViewModel(userDefaults: harness.userDefaults),
                    lifecycleCoordinator: iOSAppLifecycleCoordinator(store: harness.store, userDefaults: harness.userDefaults),
                    clipboardBanner: ClipboardBannerController(), autoFillHelper: helper, initialPage: page
                )
                let root = UIViewController()
                window.rootViewController = root
                let host = UIHostingController(rootView: content)
                host.traitOverrides.horizontalSizeClass = .compact
                root.addChild(host)
                host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 568)
                root.view.addSubview(host.view)
                host.didMove(toParent: root)
                window.isHidden = false
                try await settle(window)
                let form = try XCTUnwrap(collection(in: host.view))
                XCTAssertTrue(helper.hasCheckedStatus)
                XCTAssertFalse(helper.isEnabled)
                XCTAssertEqual(form.traitCollection.preferredContentSizeCategory, size)
                XCTAssertEqual(form.bounds.width, 320, accuracy: 1)
                let sections = (0..<form.numberOfSections).filter { form.numberOfItems(inSection: $0) > 0 }
                XCTAssertEqual(sections.map { form.numberOfItems(inSection: $0) }, expected, page?.rawValue ?? "Settings")
                let context = "\(page?.rawValue ?? "Settings") \(size.rawValue)"
                let heights = try await measureRows(in: form, sections: sections, window: window, context: context)
                if page == nil {
                    let summary = try XCTUnwrap(heights.dropFirst(4).first)
                    if size == .large {
                        normalSummary = summary
                    } else {
                        XCTAssertGreaterThan(summary, try XCTUnwrap(normalSummary), context)
                        XCTAssertGreaterThan(summary, try XCTUnwrap(heights.first), context)
                    }
                }
            }
        }
    }

    @MainActor
    private func measureRows(
        in form: UICollectionView, sections: [Int], window: UIWindow, context: String
    ) async throws -> [CGFloat] {
        @MainActor func visible(_ row: UICollectionViewCell) -> Bool {
            form.bounds.inset(by: form.adjustedContentInset).insetBy(dx: -1, dy: -1).contains(row.frame)
        }
        var previous: IndexPath?
        var heights = [CGFloat]()
        for section in sections {
            for item in 0..<form.numberOfItems(inSection: section) {
                let path = IndexPath(item: item, section: section)
                let location = "\(context) section \(section) row \(item)"
                if form.cellForItem(at: path).map({ visible($0) }) != true {
                    form.scrollToItem(at: path, at: .centeredVertically, animated: false)
                    try await settle(window)
                }
                let row = try XCTUnwrap(form.cellForItem(at: path), location)
                XCTAssertTrue(visible(row), location)
                XCTAssertGreaterThanOrEqual(row.frame.height, 44, location)
                let center = CGPoint(x: row.frame.midX, y: row.frame.midY)
                XCTAssertEqual(form.indexPathForItem(at: center), path, location)
                if let previous {
                    let upper = try XCTUnwrap(form.layoutAttributesForItem(at: previous), location)
                    let lower = try XCTUnwrap(form.layoutAttributesForItem(at: path), location)
                    let scale = form.traitCollection.displayScale
                    XCTAssertGreaterThan(scale, 0)
                    let bottom = upper.center.y * scale + upper.size.height * scale / 2
                    let top = lower.center.y * scale - lower.size.height * scale / 2
                    XCTAssertLessThanOrEqual(bottom, top, "\(location) after \(previous)")
                    if let neighbor = form.cellForItem(at: previous) {
                        XCTAssertLessThanOrEqual(
                            (neighbor.frame.maxY * scale).rounded(), (row.frame.minY * scale).rounded(), location
                        )
                    }
                }
                previous = path
                heights.append(row.frame.height)
            }
        }
        return heights
    }
}
