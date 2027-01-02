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
        try measure(form, state: "enabled", rows: 3, checkBounds: true)

        continuation.yield(false)
        await helper.refreshStatus()
        try await settle(window)
        XCTAssertFalse(helper.isEnabled)
        XCTAssertTrue(helper.canRequestTurnOn)
        try measure(form, state: "disabled", rows: 4, checkBounds: true)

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
            splitViewModel: VaultSplitViewModel(),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: harness.store, userDefaults: harness.userDefaults),
            clipboardBanner: ClipboardBannerController(),
            autoFillHelper: helper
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
        if let list = view as? UICollectionView { return list }
        for child in view.subviews {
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
    private func measure(_ form: UICollectionView, state: String, rows: Int, checkBounds: Bool = false) throws {
        let sections = (0..<form.numberOfSections).filter { form.numberOfItems(inSection: $0) > 0 }
        let section = try XCTUnwrap(sections.dropLast().last)
        let count = form.numberOfItems(inSection: section)
        let frames = try (0..<count).map { item in
            let path = IndexPath(item: item, section: section)
            return try XCTUnwrap(form.cellForItem(at: path)).frame
        }
        let heights = frames.map { Int($0.height.rounded()) }
        let gaps = zip(frames, frames.dropFirst()).map { Int(($1.minY - $0.maxY).rounded()) }
        print("AutoFill \(state) heights=\(heights) gaps=\(gaps)")
        let last = try XCTUnwrap(frames.last)
        if checkBounds {
            let rect = frames.reduce(CGRect.null) { $0.union($1) }
            XCTAssertTrue(form.bounds.contains(rect))
            #if AUTOFILL_ROW_REVIEW
            let image = UIGraphicsImageRenderer(bounds: rect).image { _ in
                XCTAssertTrue(form.drawHierarchy(in: form.bounds, afterScreenUpdates: true))
            }
            let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
            attachment.name = "autofill-\(state)"
            attachment.lifetime = .keepAlways
            add(attachment)
            #endif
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
