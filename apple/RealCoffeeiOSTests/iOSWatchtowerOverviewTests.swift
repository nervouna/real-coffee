import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSWatchtowerOverviewTests: XCTestCase {
    @MainActor
    func testMetricValuesFollowTheReportIncludingLargeAndEmptyTotals() {
        let empty = WatchtowerAuditSummary.build(from: [], report: nil)
        XCTAssertEqual(WatchtowerOverview(summary: empty).metrics.map(\.value), Array(repeating: "0", count: 6))

        let findings = WatchtowerAuditSummary.build(from: iOSUITestFixture.watchtowerItems(), report: nil)
        XCTAssertEqual(findings.reusedPasswordGroups.count, 1)
        XCTAssertEqual(findings.reusedItemCount, 3)
        let report = WatchtowerAuditSummary(
            totalLogins: 1_234_567, weakPasswords: findings.weakPasswords,
            reusedPasswordGroups: findings.reusedPasswordGroups, reusedItemCount: findings.reusedItemCount,
            missingTwoFactor: findings.missingTwoFactor, expiringCredentials: findings.expiringCredentials,
            oldPasswords: findings.oldPasswords, httpFindings: findings.httpFindings
        )
        let overview = WatchtowerOverview(summary: report)
        XCTAssertEqual(overview.metrics.map(\.value), ["1234567", "2", "3", "4", "1", "5"])
        XCTAssertEqual(overview.metrics.map(\.title), [
            "Logins", "Weak", "Reused", "Missing 2FA", "≥ 365 days", "HTTP sites",
        ])
        let host = UIHostingController(rootView: overview.dynamicTypeSize(.large))
        let wide = host.sizeThatFits(in: CGSize(width: 330, height: 1200))
        let narrow = host.sizeThatFits(in: CGSize(width: 220, height: 1200))
        XCTAssertLessThanOrEqual(wide.width, 330)
        XCTAssertLessThan(wide.height, 6 * 44)
        XCTAssertLessThanOrEqual(narrow.width, 220)
        XCTAssertGreaterThan(narrow.height, wide.height)
    }

    @MainActor
    func testNarrowWatchtowerReflowsAtLargeTextAndKeepsRelatedRowsTogether() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let expiring = iOSTestFixtures.login(
            id: "api", name: "Expiring", password: nil, fields: [
                FfiVaultField(name: "Real Coffee kind", fieldType: .text, value: "api-credential", linkedId: nil),
                FfiVaultField(name: "Expires", fieldType: .text, value: "2000-01-01", linkedId: nil),
            ]
        )
        harness.engine.storedItems = iOSUITestFixture.watchtowerItems() + [expiring]
        harness.engine.currentStatus = .unlocked
        try await harness.store.bootstrap()
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let container = UIViewController()
        window.rootViewController = container
        window.traitOverrides.preferredContentSizeCategory = .large
        let host = UIHostingController(rootView: iOSWatchtowerView(
            store: harness.store, splitViewModel: VaultSplitViewModel(userDefaults: harness.userDefaults),
            clipboardBanner: ClipboardBannerController()
        ))
        container.addChild(host)
        container.view.addSubview(host.view)
        host.view.frame = CGRect(x: 0, y: 0, width: 280, height: 2400)
        host.didMove(toParent: container)
        window.isHidden = false

        let standard = try await measure(host.view, category: .large, minimumRows: 3)
        window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        let larger = try await measure(host.view, category: .accessibilityLarge, minimumRows: 6)
        XCTAssertGreaterThan(larger.summary, standard.summary)
        XCTAssertGreaterThan(larger.finding, standard.finding)
    }

    @MainActor
    private func measure(
        _ root: UIView, category: UIContentSizeCategory, minimumRows: Int
    ) async throws -> (summary: CGFloat, finding: CGFloat) {
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let number = UIFont.preferredFont(forTextStyle: .title2, compatibleWith: traits).lineHeight
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits).lineHeight
        let minimum = CGFloat(minimumRows) * (number + caption)
        let deadline = ContinuousClock.now + .seconds(5)
        var previous = [CGRect]()
        var rows = [Int]()
        var heights = [CGFloat]()
        repeat {
            try await Task.sleep(for: .milliseconds(60))
            root.layoutIfNeeded()
            guard let list = collection(in: root), list.traitCollection.preferredContentSizeCategory == category else {
                continue
            }
            let sections = (0..<list.numberOfSections).filter { list.numberOfItems(inSection: $0) > 0 }
            rows = sections.map { list.numberOfItems(inSection: $0) }
            guard rows == [1, 2, 3, 4, 1, 1, 5] else { continue }
            let frames = sections.prefix(3).flatMap { section in
                (0..<list.numberOfItems(inSection: section)).compactMap { index in
                    list.cellForItem(at: IndexPath(item: index, section: section))?.frame
                }
            }
            heights = frames.map(\.height)
            guard frames.count == 6, frames[0].height >= minimum else { continue }
            defer { previous = frames }
            guard frames == previous else { continue }
            XCTAssertEqual(list.bounds.width, 280, accuracy: 1)
            if category == .large {
                XCTAssertLessThan(frames[0].height, 6 * (number + caption))
            }
            for frame in frames {
                XCTAssertFalse(frame.isEmpty)
                XCTAssertGreaterThanOrEqual(frame.minX, 0)
                XCTAssertLessThanOrEqual(frame.maxX, list.bounds.width)
            }
            XCTAssertLessThan(frames[0].maxY, frames[1].minY)
            XCTAssertEqual(frames[1].maxY, frames[2].minY, accuracy: 0.5)
            XCTAssertLessThan(frames[2].maxY, frames[3].minY)
            XCTAssertEqual(frames[3].maxY, frames[4].minY, accuracy: 0.5)
            XCTAssertEqual(frames[4].maxY, frames[5].minY, accuracy: 0.5)
            return (frames[0].height, frames[1].height)
        } while ContinuousClock.now < deadline
        XCTFail("Watchtower \(category.rawValue), rows \(rows), heights \(heights), minimum summary \(minimum)")
        return (.zero, .zero)
    }

    @MainActor
    private func collection(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView, list.bounds.height > 300 { return list }
        for child in view.subviews {
            if let list = collection(in: child) { return list }
        }
        return nil
    }
}
