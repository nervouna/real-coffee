import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSFilterBarLayoutTests: XCTestCase {
    func testBothRestingEdgesUseOnlyTheMarginInsideTheColumn() throws {
        for direction in [LayoutDirection.leftToRight, .rightToLeft] {
            try checkEdges(columnWidth: 402, gutter: 0, cardInset: 16, direction: direction)
            try checkEdges(columnWidth: 440, gutter: 0, cardInset: 20, direction: direction)
            try checkEdges(columnWidth: 384, gutter: 10, cardInset: 16, direction: direction)
            try checkEdges(columnWidth: 480, gutter: 10, cardInset: 20, direction: direction)
        }
    }

    private func checkEdges(
        columnWidth: CGFloat, gutter: CGFloat, cardInset: CGFloat, direction: LayoutDirection
    ) throws {
        var layout = iOSFilterBarLayout()
        let column = CGRect(x: gutter, y: 75, width: columnWidth, height: 48)
        let card = column.insetBy(dx: cardInset, dy: 0)
        layout.measure(column, expanded: true)
        XCTAssertNil(layout.viewport)
        layout.measure(card, expanded: false)
        XCTAssertTrue(layout.expanded)
        XCTAssertNil(layout.margins(for: direction))
        layout.measure(column, expanded: false)
        let safe = EdgeInsets(top: 0, leading: gutter, bottom: 0, trailing: 0)
        let viewport = iOSFilterBarLayout.horizontalBounds(column, safeArea: safe, direction: direction)
        layout.measure(viewport, expanded: true)
        let margins = try XCTUnwrap(layout.margins(for: direction))
        XCTAssertEqual(margins.leading, cardInset - gutter)
        XCTAssertEqual(margins.trailing, cardInset)
        let left = direction == .rightToLeft ? margins.trailing : margins.leading
        let right = direction == .rightToLeft ? margins.leading : margins.trailing
        XCTAssertEqual(viewport.minX + left + iOSLayout.contentInset, card.minX + 16, accuracy: 1)
        XCTAssertEqual(viewport.maxX - right - iOSLayout.contentInset, card.maxX - 16, accuracy: 1)
        layout.measure(column, expanded: true)
        let updated = try XCTUnwrap(layout.margins(for: direction))
        XCTAssertEqual(updated.leading, cardInset)
        XCTAssertEqual(updated.trailing, cardInset)
    }

    @MainActor
    func testMountedListKeepsBothEndsAlignedAfterResizeAndSearchInBothAppearances() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        let longName = "Northwind design and engineering shared services in Singapore"
        harness.engine.storedItems = [
            iOSTestFixtures.login(id: "long", name: longName, favorite: true),
            iOSTestFixtures.login(id: "service", name: "Service", isApiCredential: true),
            iOSTestFixtures.card(id: "card", name: "Card"),
            iOSTestFixtures.identity(id: "identity", name: "Identity"),
            iOSTestFixtures.sshKey(id: "key", name: "Key"),
            iOSTestFixtures.secureNote(id: "note", name: "Note", notes: "Checklist"),
            iOSTestFixtures.secureNote(id: "config", name: "Config", notes: "REGION=west"),
            iOSTestFixtures.login(id: "removed", name: longName, deletedDate: "2026-12-20T00:00:00Z"),
        ]
        for index in 1...4 {
            harness.engine.storedItems.append(iOSTestFixtures.login(id: "row-\(index)", name: "Office \(index)"))
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "layout@example.invalid", masterPassword: UUID().uuidString
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        let vault = iOSVaultListView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: store, userDefaults: harness.userDefaults),
            selectedTab: .constant(.vault)
        )
        let root = UIViewController()
        let host = UIHostingController(rootView: vault)
        window.rootViewController = root
        root.addChild(host)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.tintColor = .systemBlue
        window.isHidden = false

        let counts: [(VaultSidebarSection, Int)] = [
            (.allItems, 11), (.favorites, 1), (.logins, 5), (.apiCredentials, 1), (.secureNotes, 2),
            (.environments, 1), (.cards, 1), (.identities, 1), (.sshKeys, 1), (.trash, 1),
        ]
        XCTAssertEqual(iOSVaultCategories.chips.map(\.section), counts.map { $0.0 })
        for style in [UIUserInterfaceStyle.light, .dark] {
            window.overrideUserInterfaceStyle = style
            host.view.frame = window.bounds
            model.searchQuery = ""
            for (section, rows) in counts {
                model.selectVaultSection(section, store: store)
                XCTAssertEqual(model.selectedSection, section)
                XCTAssertEqual(model.count(for: section, in: store), rows)
                try await checkSelection(in: window, column: host.view.frame, section: section, rows: rows)
            }

            host.view.frame = window.bounds.insetBy(dx: 10, dy: 0)
            model.searchQuery = "Northwind"
            try await checkSelection(in: window, column: host.view.frame, section: .trash, rows: 1)
            model.selectVaultSection(.allItems, store: store)
            try await checkSelection(in: window, column: host.view.frame, section: .allItems, rows: 1)
            XCTAssertEqual(model.filteredItems(in: store).map(\.id), ["long"])
            XCTAssertEqual(model.count(for: .allItems, in: store), 11)
        }
    }

    @MainActor
    private func checkSelection(
        in window: UIWindow, column: CGRect, section: VaultSidebarSection, rows: Int
    ) async throws {
        var previous: ClosedRange<CGFloat>?
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try await Task.sleep(for: .milliseconds(75))
            window.layoutIfNeeded()
            guard let list = descendant(UICollectionView.self, in: window),
                  list.traitCollection.userInterfaceStyle == window.overrideUserInterfaceStyle else { continue }
            let sections = (0..<list.numberOfSections).filter { list.numberOfItems(inSection: $0) > 0 }
            guard sections.count == 2, list.numberOfItems(inSection: sections[1]) == rows,
                  let filter = list.cellForItem(at: IndexPath(item: 0, section: sections[0])),
                  let scroller = descendant(UIScrollView.self, in: filter),
                  scroller.contentSize.width > scroller.bounds.width,
                  let item = list.cellForItem(at: IndexPath(item: 0, section: sections[1]))
            else { continue }
            let card = item.convert(item.bounds, to: window)
            let bar = scroller.convert(scroller.bounds, to: window)
            let bounds = list.convert(list.bounds, to: window)
            let expected = if #available(iOS 26.0, *) { bounds } else { card }
            guard abs(bounds.minX - column.minX) <= 1, abs(bounds.maxX - column.maxX) <= 1,
                  abs(bar.minX - expected.minX) <= 1, abs(bar.maxX - expected.maxX) <= 1,
                  window.bounds.contains(bar), !bar.isEmpty else { continue }
            let strip = CGRect(x: bar.minX, y: bar.midY, width: bar.width, height: 1)
            guard let range = try selectedPixels(in: strip, window: window) else { continue }
            defer { previous = range }
            guard range == previous, range.lowerBound > bar.minX, range.upperBound < bar.maxX else { continue }
            if section == .allItems, abs(range.lowerBound - card.minX - 16) > 1 { continue }
            if section == .trash, abs(card.maxX - range.upperBound - 16) > 1 { continue }
            return
        } while ContinuousClock.now < deadline
        XCTFail("Selected chip did not settle inside its column for \(section)")
        throw CancellationError()
    }

    @MainActor
    private func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let target = view as? T { return target }
        for child in view.subviews {
            if let target = descendant(type, in: child) { return target }
        }
        return nil
    }

    @MainActor
    private func selectedPixels(in strip: CGRect, window: UIWindow) throws -> ClosedRange<CGFloat>? {
        let image = UIGraphicsImageRenderer(bounds: strip).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: source.width, height: 1, bitsPerComponent: 8,
                bytesPerRow: source.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(source, in: CGRect(x: 0, y: 0, width: CGFloat(source.width), height: 1))
        }
        let blue = (0..<source.width).filter { Int(pixels[$0 * 4 + 2]) - Int(pixels[$0 * 4]) > 100 }
        guard let first = blue.first, let last = blue.last else { return nil }
        return (strip.minX + CGFloat(first) / image.scale)...(strip.minX + CGFloat(last + 1) / image.scale)
    }
}
