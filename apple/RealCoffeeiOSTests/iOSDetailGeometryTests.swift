import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

final class iOSDetailGeometryTests: XCTestCase {
    @MainActor
    func testEachDividerIsOnePhysicalPixelAcrossTheWholeFieldWidth() throws {
        for scheme in [ColorScheme.light, .dark] {
            for scale in [2, 3] {
                try checkDividers([44, 61], width: 320, scheme: scheme, scale: scale)
                try checkDividers([71, 44, 90], width: 610, scheme: scheme, scale: scale)
            }
        }
    }

    @MainActor
    private func checkDividers(_ heights: [Int], width: Int, scheme: ColorScheme, scale: Int) throws {
        let group = iOSDetailGroup {
            ForEach(heights.indices, id: \.self) { index in
                Color.clear.frame(height: CGFloat(heights[index])).detailRow()
            }
        }
        .frame(width: CGFloat(width))
        .environment(\.displayScale, CGFloat(scale))
        .environment(\.colorScheme, scheme)
        let renderer = ImageRenderer(content: group)
        renderer.scale = CGFloat(scale)
        let image = try XCTUnwrap(renderer.cgImage)
        XCTAssertEqual(image.width, width * scale)
        let inset = 19 * scale
        var y = 16 * scale
        for height in heights.dropLast() {
            y += (height + 22) * scale
            let rect = CGRect(x: 0, y: CGFloat(y - 2), width: CGFloat(image.width), height: 5)
            let strip = try XCTUnwrap(image.cropping(to: rect))
            guard strip.height == 5, strip.width == image.width else {
                return XCTFail("The separator is outside the detail group")
            }
            let pixels = try brightness(strip)
            let center = image.width * 2 + image.width / 2
            let line = pixels[center]
            let background = pixels[center - image.width]
            XCTAssertGreaterThan(abs(Int(line) - Int(background)), 10)
            let divider = pixels[(2 * image.width + inset)..<(3 * image.width - inset)]
            XCTAssertTrue(divider.allSatisfy { $0 == line })
            for x in [inset, image.width / 2, image.width - inset - 1] {
                let column = (0..<5).map { pixels[$0 * image.width + x] }
                XCTAssertEqual(column, [background, background, line, background, background])
            }
            XCTAssertEqual(pixels[2 * image.width + inset - 1], background)
            XCTAssertEqual(pixels[3 * image.width - inset], background)
            y += 1
        }
    }

    private func brightness(_ image: CGImage) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height)
        try buffer.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return buffer
    }

    @MainActor
    func testLargeTypeGridWrapsAndScalesWithoutLosingTheLastCell() throws {
        let value = String(repeating: "A", count: 16) + "7"
        for (width, rows) in [(360, 3), (680, 2)] {
            let normal = try grid(value, width: width, size: .large)
            XCTAssertEqual(normal.width, width * 2)
            XCTAssertEqual(normal.height, (40 + rows * 72 + (rows - 1) * 8) * 2)
            let accessible = try grid(value, width: width, size: .accessibility2)
            XCTAssertEqual(accessible.width, normal.width)
            XCTAssertGreaterThan(accessible.height, normal.height)
        }
    }

    @MainActor
    private func grid(_ value: String, width: Int, size: DynamicTypeSize) throws -> CGImage {
        let grid = iOSLargeTypeGrid(value: value, width: CGFloat(width))
            .frame(width: CGFloat(width))
            .dynamicTypeSize(size)
            .environment(\.displayScale, 2)
        let renderer = ImageRenderer(content: grid)
        renderer.scale = 2
        return try XCTUnwrap(renderer.cgImage)
    }
}

extension iOSDetailGeometryTests {
    @MainActor
    func testDetailsAndEditorsAtCompactAndRegularWidths() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let store = harness.store
        store.showWebsiteIcons = false
        let name = "Northwind design and engineering shared services in Singapore"
        let examples: [(FfiVaultItem, [Int])] = [
            (iOSTestFixtures.login(id: "login", name: name), [5, 3, 2, 4, 1]),
            (iOSTestFixtures.login(id: "api", name: name, isApiCredential: true), [4, 5, 4, 1]),
            (iOSTestFixtures.card(id: "card", name: name), [5, 5, 4, 1]),
            (iOSTestFixtures.identity(id: "identity", name: name), [5, 6, 9, 3, 4, 1]),
            (iOSTestFixtures.secureNote(id: "note", name: name, notes: nil), [5, 4, 2]),
            (iOSTestFixtures.sshKey(id: "ssh", name: name), [5, 2, 4, 1]),
        ]
        harness.engine.storedItems = examples.map { example in
            var item = example.0
            item.creationDate = "2026-12-08T09:42:01Z"
            item.revisionDate = "2026-12-18T14:23:00Z"
            item.notes = String(repeating: "Synthetic detail line\n", count: 32)
            return item
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "geometry@example.invalid", masterPassword: UUID().uuidString
        )
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        for size in [UserInterfaceSizeClass.compact, .regular] {
            for (sample, counts) in examples {
                let item = try XCTUnwrap(store.publishedItem(for: sample.id))
                try await checkDetail(item, harness: harness, size: size, in: window)
                try await checkEditor(item, counts: counts, store: store, size: size, in: window)
                window.rootViewController = nil
            }
        }
    }

    @MainActor
    private func checkDetail(
        _ item: FfiVaultItem, harness: iOSTestStoreHarness, size: UserInterfaceSizeClass, in window: UIWindow
    ) async throws {
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.openItemDetail(id: item.id)
        let detail = iOSItemDetailContainerView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(), itemId: item.id
        )
        let scroll = try await mount(detail, size: size, in: window, lookingFor: UIScrollView.self)
        let access = try XCTUnwrap(iOSDetailAccess(
            store: store, splitViewModel: model, item: item, showsVaultItem: false
        ))
        XCTAssertTrue(access.canReadFields)
        XCTAssertEqual(iOSItemDetailLayout(item: item).dateLines.count, 2)
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        XCTAssertGreaterThan(bottom, 0)
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        scroll.layoutIfNeeded()
        XCTAssertEqual(scroll.contentOffset.y, bottom, accuracy: 1)
    }

    @MainActor
    private func checkEditor(
        _ item: FfiVaultItem, counts: [Int], store: VaultStore, size: UserInterfaceSizeClass, in window: UIWindow
    ) async throws {
        let mode = item.isApiCredential ? ItemEditorMode.createApiCredential : .create(item.cipherType)
        mode.draft.name = item.name
        mode.draft.addCustomField()
        mode.draft.addCustomField(secret: true)
        if let card = item.card { mode.draft.cardNumber = card.number ?? "" }
        let draft = mode.draft.editFingerprint
        let editor = iOSItemEditorSheet(store: store, mode: mode)
        let form = try await mount(editor, size: size, in: window, lookingFor: UICollectionView.self)
        let sections = (0..<form.numberOfSections).filter { form.numberOfItems(inSection: $0) > 0 }
        let actual = sections.map { form.numberOfItems(inSection: $0) }
        XCTAssertEqual(actual, counts)
        guard actual == counts else { throw CancellationError() }
        let custom = try XCTUnwrap(sections.dropLast().last)
        let path = IndexPath(item: 1, section: custom)
        form.scrollToItem(at: path, at: .centeredVertically, animated: false)
        form.layoutIfNeeded()
        let row = try XCTUnwrap(form.cellForItem(at: path))
        XCTAssertGreaterThan(row.frame.height, 44)
        XCTAssertTrue(form.bounds.intersects(row.frame))
        XCTAssertEqual(mode.draft.editFingerprint, draft)
        XCTAssertEqual(mode.draft.customFields.map(\.fieldType), [.text, .hidden])
        XCTAssertEqual(mode.draft.state(for: nil, in: store), .current)
    }

    @MainActor
    private func mount<Content: View, Scroll: UIScrollView>(
        _ content: Content, size: UserInterfaceSizeClass, in window: UIWindow, lookingFor: Scroll.Type
    ) async throws -> Scroll {
        let compact = size == .compact
        let width: CGFloat = compact ? 360 : 680
        let root = UIViewController()
        window.rootViewController = root
        window.overrideUserInterfaceStyle = compact ? .light : .dark
        let column = content
            .environment(\.horizontalSizeClass, size)
            .dynamicTypeSize(compact ? .accessibility1 : .large)
        let host = UIHostingController(rootView: column)
        root.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: width, height: 560)
        root.view.addSubview(host.view)
        host.didMove(toParent: root)
        window.isHidden = false
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            try await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
            if let scroll = descendant(lookingFor, in: host.view),
               abs(scroll.bounds.width - width) <= 1, scroll.bounds.height > 300,
               scroll.contentSize.height > scroll.bounds.height {
                return scroll
            }
        } while ContinuousClock.now < deadline
        XCTFail("The detail or editor did not lay out in its column")
        throw CancellationError()
    }

    @MainActor
    private func descendant<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = descendant(type, in: child) { return match }
        }
        return nil
    }
}
