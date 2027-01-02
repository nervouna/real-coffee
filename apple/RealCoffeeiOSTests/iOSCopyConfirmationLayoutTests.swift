import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSCopyConfirmationLayoutTests: XCTestCase {
    @MainActor
    func testDismissAndUntimedExpiryPreserveTheCopyWhileClearAndTimedExpiryRemoveIt() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let board = harness.pasteboard
        let banner = ClipboardBannerController()
        defer { banner.dismiss() }

        store.clipboardClearTimeoutSeconds = 30
        banner.copySensitive(UUID().uuidString, label: "Card Number", store: store)
        XCTAssertEqual(board.numberOfItems, 1)
        let change = board.changeCount
        banner.dismiss()
        XCTAssertFalse(banner.isVisible)
        XCTAssertNil(banner.expiresAt)
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(board.numberOfItems, 1)

        banner.copySensitive(UUID().uuidString, label: "Password", store: store)
        XCTAssertGreaterThan(board.changeCount, change)
        banner.clearClipboardNow(store: store)
        XCTAssertFalse(banner.isVisible)
        XCTAssertEqual(board.numberOfItems, 0)

        store.clipboardClearTimeoutSeconds = 0.25
        banner.copySensitive(UUID().uuidString, label: "Card Number", store: store)
        XCTAssertNotNil(banner.expiresAt)
        store.clipboardClearTimeoutSeconds = 0
        banner.copySensitive(UUID().uuidString, label: "Password", store: store)
        let replacement = board.changeCount
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(banner.isVisible)
        XCTAssertEqual(banner.copiedLabel, "Password")
        XCTAssertNil(banner.remainingSeconds())
        try await waitUntil { !banner.isVisible }
        XCTAssertNil(banner.copiedLabel)
        XCTAssertEqual(board.changeCount, replacement)
        XCTAssertEqual(board.numberOfItems, 1)

        store.clipboardClearTimeoutSeconds = 0.25
        banner.copySensitive(UUID().uuidString, label: "Card Number", store: store)
        XCTAssertTrue(banner.isVisible)
        try await waitUntil { !banner.isVisible && board.numberOfItems == 0 }
        XCTAssertNil(banner.expiresAt)
    }

    @MainActor
    func testConfirmationReservesSpaceAboveTheSafeEdgeWithoutATabBar() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
        defer { window.isHidden = true }
        let root = UIViewController()
        window.rootViewController = root
        window.isHidden = false
        root.view.layoutIfNeeded()
        for width: CGFloat in [320, 834] {
            let normal = try await reservedHeight(width: width, size: .large, store: harness.store, root: root)
            let large = try await reservedHeight(width: width, size: .accessibility2, store: harness.store, root: root)
            XCTAssertGreaterThan(large, normal)
        }
    }

    @MainActor
    private func reservedHeight(
        width: CGFloat, size: DynamicTypeSize, store: VaultStore, root: UIViewController
    ) async throws -> CGFloat {
        let banner = ClipboardBannerController()
        defer { banner.dismiss() }
        let bottom: CGFloat = width == 320 ? 34 : 20
        let height: CGFloat = 640
        let baseline = CGSize(width: width, height: height - bottom)
        var available = CGSize.zero
        let content = Color.clear
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Color.clear.frame(height: 1)
                    .onGeometryChange(for: CGSize.self) { proxy in
                        let edge = proxy.frame(in: .named("confirmationHost"))
                        return CGSize(width: edge.width, height: edge.maxY)
                    } action: { frame in
                        available = frame
                    }
            }
            .modifier(ClipboardCountdownBanner(store: store, controller: banner))
            .coordinateSpace(name: "confirmationHost")
            .dynamicTypeSize(size)
        let host = UIHostingController(rootView: content)
        root.addChild(host)
        host.additionalSafeAreaInsets.bottom = bottom
        host.view.frame = CGRect(x: 0, y: root.view.safeAreaInsets.top, width: width, height: height)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        @MainActor
        func measurement() -> String {
            "Width \(width), size \(size), bottom \(host.view.safeAreaInsets.bottom), safe edge \(available)"
        }
        try await waitUntil(detail: measurement()) {
            host.view.safeAreaInsets.bottom == bottom && available == baseline
        }
        store.clipboardClearTimeoutSeconds = 30
        banner.showSensitiveCopy(label: "Card Number", store: store, now: .now)
        let minimum = iOSLayout.minimumControlHeight + iOSLayout.bannerInsets.top
            + iOSLayout.bannerInsets.bottom + iOSLayout.controlGap
        try await waitUntil(detail: measurement()) {
            available.width == width && available.height > 0 && available.height <= baseline.height - minimum
        }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(available.width, width, measurement())
        XCTAssertGreaterThan(available.height, 0, measurement())
        let reserved = baseline.height - available.height
        XCTAssertGreaterThanOrEqual(reserved, minimum, measurement())
        banner.dismiss()
        try await waitUntil(detail: measurement()) {
            host.view.safeAreaInsets.bottom == bottom && available == baseline
        }
        return reserved
    }

    @MainActor
    private func waitUntil(
        detail: @autoclosure () -> String = "",
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Clipboard confirmation did not reach the expected state. \(detail())", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
