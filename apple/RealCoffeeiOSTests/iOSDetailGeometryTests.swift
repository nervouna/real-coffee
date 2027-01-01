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
            let changed = String(value.dropLast()) + "1"
            let inset: CGFloat = 20 * 2
            let last = CGRect(x: inset, y: CGFloat(normal.height) - inset - 72 * 2, width: 40 * 2, height: 72 * 2)
            let alternate = try grid(changed, width: width, size: .large)
            let seven = try alpha(XCTUnwrap(normal.cropping(to: last)))
            let one = try alpha(XCTUnwrap(alternate.cropping(to: last)))
            XCTAssertTrue(seven.contains { $0 > 0 } && seven != one)
            let scaled = try grid(changed, width: width, size: .accessibility2)
            XCTAssertEqual(scaled.width, accessible.width)
            XCTAssertEqual(scaled.height, accessible.height)
            let showsLastGlyph = try alpha(scaled) != alpha(accessible)
            XCTAssertTrue(showsLastGlyph)
        }
    }

    private func alpha(_ image: CGImage) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try buffer.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        return stride(from: 3, to: buffer.count, by: 4).map { buffer[$0] }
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
        let examples: [(FfiVaultItem, String, String, [Int])] = [
            (iOSTestFixtures.login(id: "login", name: name), "Username", "alice", [5, 3, 2, 4, 1]),
            (iOSTestFixtures.login(id: "api", name: name, isApiCredential: true), "Key ID", "alice", [4, 5, 4, 1]),
            (iOSTestFixtures.card(id: "card", name: name), "Cardholder", "Alice Example", [5, 5, 4, 1]),
            (iOSTestFixtures.identity(id: "identity", name: name), "First Name", "Alice", [5, 6, 9, 3, 4, 1]),
            (iOSTestFixtures.secureNote(id: "note", name: name, notes: nil), "Notes", "Field memo", [5, 4, 2]),
            (iOSTestFixtures.sshKey(id: "ssh", name: name), "Private Key", "••••••••••••", [5, 2, 4, 1]),
        ]
        harness.engine.storedItems = examples.map { example in
            var item = example.0
            item.creationDate = "2026-12-08T09:42:01Z"
            item.revisionDate = "2026-12-18T14:23:00Z"
            item.notes = "Field memo\n" + String(repeating: "Synthetic detail line\n", count: 32)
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
            for (sample, label, value, counts) in examples {
                let item = try XCTUnwrap(store.publishedItem(for: sample.id))
                try await checkDetail(item, label: label, value: value, harness: harness, size: size, in: window)
                try await checkEditor(item, counts: counts, store: store, size: size, in: window)
                window.rootViewController = nil
            }
        }
    }

    @MainActor
    private func checkDetail(
        _ item: FfiVaultItem, label: String, value: String,
        harness: iOSTestStoreHarness, size: UserInterfaceSizeClass, in window: UIWindow
    ) async throws {
        let store = harness.store
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.openItemDetail(id: item.id)
        let detail = iOSItemDetailContainerView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(), itemId: item.id
        )
        let updatedDate = try XCTUnwrap(item.revisionDate)
        let createdDate = try XCTUnwrap(item.creationDate)
        let dates = ["Updated \(vaultDateDisplayText(updatedDate))", "Created \(vaultDateDisplayText(createdDate))"]
        let mounted = DetailText()
        let reference = DetailText()
        let column = mounted.observe(detail).background {
            reference.observe(VStack(alignment: .leading) {
                Text(label)
                    .font(item.cipherType == .secureNote ? .subheadline.weight(.medium) : .footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(item.cipherType == .sshKey ? .system(.body, design: .monospaced) : .body)
                ForEach(dates, id: \.self) { date in
                    Text(date).font(.footnote).foregroundStyle(.secondary)
                }
            })
            .frame(width: size == .compact ? 290 : 610)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        let scroll = try await mount(column, size: size, in: window, lookingFor: UIScrollView.self)
        let access = try XCTUnwrap(iOSDetailAccess(
            store: store, splitViewModel: model, item: item, showsVaultItem: false
        ))
        XCTAssertTrue(access.canReadFields)
        XCTAssertEqual(iOSItemDetailLayout(item: item).dateLines.count, 2)
        let deadline = ContinuousClock.now + .seconds(3)
        while reference.entries.count != 4 || mounted.entries.count < 5 {
            guard ContinuousClock.now < deadline else { return XCTFail("Missing mounted detail text") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let expected = reference.entries.sorted { $0.origin.y < $1.origin.y }
        let title = try XCTUnwrap(mounted.entries.min { $0.origin.y < $1.origin.y })
        XCTAssertEqual(title.origin.x, 80, accuracy: 1)
        XCTAssertGreaterThan(title.layout.count, 1)
        XCTAssertGreaterThan(title.height, 40)
        let field = try match(expected[0], in: mounted)
        let content = try match(expected[1], in: mounted)
        XCTAssertEqual(field.origin.x, 35, accuracy: 1)
        XCTAssertEqual(content.origin.x, field.origin.x, accuracy: 1)
        XCTAssertGreaterThanOrEqual(field.origin.y, title.origin.y + title.height)
        XCTAssertGreaterThanOrEqual(content.origin.y, field.origin.y + field.height)
        let firstLine = try XCTUnwrap(content.layout.first)
        XCTAssertLessThanOrEqual(content.origin.y + firstLine.typographicBounds.rect.height, scroll.bounds.height)
        let bottom = scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
        XCTAssertGreaterThan(bottom, 0)
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        scroll.layoutIfNeeded()
        XCTAssertEqual(scroll.contentOffset.y, bottom, accuracy: 1)
        let scrollDeadline = ContinuousClock.now + .seconds(3)
        while mounted.entries.allSatisfy({ $0.origin.y >= 0 }) {
            guard ContinuousClock.now < scrollDeadline else { return XCTFail("Detail title did not scroll") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let updated = try match(expected[2], in: mounted)
        let created = try match(expected[3], in: mounted)
        XCTAssertEqual(updated.origin.x, field.origin.x, accuracy: 1)
        XCTAssertEqual(created.origin.x, field.origin.x, accuracy: 1)
        XCTAssertGreaterThan(updated.origin.y, 0)
        XCTAssertGreaterThanOrEqual(created.origin.y, updated.origin.y + updated.height)
        XCTAssertLessThanOrEqual(created.origin.y + created.height, scroll.bounds.height)
    }

    @MainActor
    private func match(
        _ reference: DetailPlacement, in mounted: DetailText, file: StaticString = #filePath, line: UInt = #line
    ) throws -> DetailPlacement {
        let target = try XCTUnwrap(reference.layout.first)
        let glyphs = try mask(target)
        XCTAssertTrue(glyphs.contains { $0 > 0 })
        let matches = try mounted.entries.filter { entry in
            guard let line = entry.layout.first,
                  abs(line.typographicBounds.width - target.typographicBounds.width) < 0.5 else { return false }
            return try mask(line) == glyphs
        }
        XCTAssertEqual(matches.count, 1, file: file, line: line)
        return try XCTUnwrap(matches.first, file: file, line: line)
    }

    @MainActor
    private func mask(_ line: Text.Layout.Line) throws -> [UInt8] {
        let bounds = line.typographicBounds.rect
        let text = Canvas { context, _ in
            context.translateBy(x: 2 - bounds.minX, y: 2 - bounds.minY)
            context.draw(line)
        }
        .frame(width: bounds.width + 4, height: bounds.height + 4)
        let renderer = ImageRenderer(content: text)
        renderer.scale = 2
        return try alpha(XCTUnwrap(renderer.cgImage))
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

private struct DetailPlacement: Equatable {
    let origin: CGPoint
    let layout: Text.Layout

    var height: CGFloat {
        layout.reduce(0) { $0 + $1.typographicBounds.rect.height }
    }
}

@MainActor
private final class DetailText {
    private(set) var entries: [DetailPlacement] = []

    func observe(_ view: some View) -> some View {
        view.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { proxy in
                let positions = layouts.map { DetailPlacement(origin: proxy[$0.origin], layout: $0.layout) }
                Color.clear.onChange(of: positions, initial: true) { _, current in
                    self.entries = current
                }
            }
            .allowsHitTesting(false)
        }
    }
}
