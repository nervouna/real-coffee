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
        var available = CGSize.zero
        let content = Color.clear
            .onGeometryChange(for: CGSize.self) { proxy in
                CGSize(width: proxy.size.width, height: proxy.size.height - proxy.safeAreaInsets.bottom)
            } action: { frame in
                available = frame
            }
            .modifier(ClipboardCountdownBanner(store: store, controller: banner))
            .safeAreaPadding(.bottom, bottom)
            .dynamicTypeSize(size)
        let host = UIHostingController(rootView: content)
        host.safeAreaRegions = []
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        try await waitUntil { available == CGSize(width: width, height: height - bottom) }
        store.clipboardClearTimeoutSeconds = 30
        banner.showSensitiveCopy(label: "Card Number", store: store, now: .now)
        let minimum = iOSLayout.minimumControlHeight + iOSLayout.bannerInsets.top
            + iOSLayout.bannerInsets.bottom + iOSLayout.controlGap
        try await waitUntil { available.height <= height - bottom - minimum }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(available.height, 0)
        let reserved = height - bottom - available.height
        XCTAssertGreaterThanOrEqual(reserved, minimum)
        banner.dismiss()
        try await waitUntil { available == CGSize(width: width, height: height - bottom) }
        return reserved
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Clipboard confirmation did not reach the expected state", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
