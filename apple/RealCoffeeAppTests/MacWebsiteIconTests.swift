import AppKit
import SwiftUI
import XCTest
@testable import RealCoffee
@testable import RealCoffeeKit

final class MacWebsiteIconTests: XCTestCase {
    @MainActor
    func testCachedIconMissingGlyphAndDisabledRowsKeepTheirLayout() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let version = try XCTUnwrap(fixture.store.itemVersion(matching: fixture.login))
        let cached = await fixture.store.websiteIcon(for: version)
        XCTAssertNotNil(cached)
        try fixture.open()
        _ = try await fixture.verifyIcons()
    }

    @MainActor
    func testListLoadsTheLoginIconAfterTheMissingIconRequestFinishes() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        try await fixture.loadMissingIcon()
        _ = try await fixture.exerciseListThenDetail()
    }

    @MainActor
    func testOffOnBeforeTheNextFrameDoesNotReviveTheOldImage() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let store = fixture.store
        let original = try XCTUnwrap(store.websiteIconTarget(for: fixture.login))
        try fixture.open()
        let initial = try await fixture.render(expectingIcon: true)
        try await fixture.waitForRequests(1)
        fixture.serveIcon = false
        store.showWebsiteIcons = false
        XCTAssertNil(store.websiteIconTarget(for: fixture.login))
        store.showWebsiteIcons = true
        let replacement = try XCTUnwrap(store.websiteIconTarget(for: fixture.login))
        XCTAssertNotEqual(original, replacement)
        XCTAssertEqual(original.version, replacement.version)
        XCTAssertFalse(store.websiteIconReady(for: original))
        try await fixture.waitForRequests(2)
        let updated = try await fixture.render(expectingIcon: false)
        XCTAssertEqual(initial.rows, updated.rows)
    }

    @MainActor
    func testDelayedIconCannotReplaceTheGlyphAfterAnItemChange() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let (delay, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        fixture.delay = delay
        try fixture.open()
        try await fixture.waitForRequests(1, pending: 1)
        let placeholder = try await fixture.render(expectingIcon: false)
        fixture.harness.engine.storedItems[0].login?.uris = []
        try fixture.store.reloadItemsFromSharedStorage()
        release.finish()
        try await fixture.waitForRequests(1)
        let updated = try await fixture.render(expectingIcon: false)
        XCTAssertEqual(placeholder.rows, updated.rows)
        XCTAssertNil(fixture.store.websiteIconTarget(for: fixture.login))
    }

    @MainActor
    func testNeitherViewKeepsAnImageAcrossLock() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let target = try XCTUnwrap(fixture.store.websiteIconTarget(for: fixture.login))
        try fixture.open()
        _ = try await fixture.render(expectingIcon: true)
        try await fixture.waitForRequests(1)
        try await fixture.store.lock()
        XCTAssertFalse(fixture.store.websiteIconReady(for: target))
        _ = try await fixture.render(expectingIcon: false)
        try await fixture.waitForRequests(1)
    }

    @MainActor
    func testRowsWaitForAnUnrelatedWriteToSettle() async throws {
        let fixture = try MacIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let gate = TrashMoveGate()
        fixture.harness.engine.trashMoveGate = gate
        let write = Task { try await fixture.store.softDeleteItem(id: fixture.note.id) }
        let waiting: MacIconFixture.Rendering
        do {
            try await gate.waitUntilEntered()
            try fixture.open()
            waiting = try await fixture.render(expectingIcon: false)
            try await fixture.waitForRequests(0)
        } catch {
            gate.open()
            _ = await write.result
            throw error
        }
        gate.open()
        try await write.value
        let loaded = try await fixture.render(expectingIcon: true)
        XCTAssertEqual(waiting.rows, loaded.rows)
        try await fixture.waitForRequests(1)
    }

    #if DEBUG && MAC_WEBSITE_ICON_REVIEW
    @MainActor
    func testVaultwardenIconsInListAndDetail() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard Bundle.main.bundleIdentifier == "io.damao.realcoffee.dev",
              environment["XCTestConfigurationFilePath"] != nil,
              let port = environment["RC_ICON_PORT"].flatMap(UInt16.init), port >= 1024,
              let digest = environment["RC_ICON_DIGEST"], digest.count == 64
        else { return XCTFail("Missing disposable icon server or isolated test host") }
        let fixture = try MacIconFixture(port: port, digest: digest)
        defer { fixture.close() }
        try await fixture.signIn()
        print("Website icon fixture readiness")
        guard await Self.iconServiceIsReady(port: port) else {
            return XCTFail("Disposable icon readiness failed")
        }
        print("Website icon fixture phase 1")
        try await fixture.loadMissingIcon()
        print("Website icon fixture phase 2")
        let images = try await fixture.exerciseListThenDetail()
        for (name, image) in [("list", images.list), ("detail", images.detail)] {
            let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            attachment.name = "website-icon-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private static func iconServiceIsReady(port: UInt16) async -> Bool {
        guard !Task.isCancelled, port >= 1024, let url = URL(string: "http://localhost:\(port)/alive") else {
            return false
        }
        let configuration = WebsiteIconHTTP.configuration
        configuration.timeoutIntervalForResource = 12
        let delegate = WebsiteIconHTTP()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
                return false
            }
            var count = 0
            for try await _ in bytes {
                guard !Task.isCancelled, count < WebsiteIconHTTP.byteLimit else { return false }
                count += 1
            }
            return !Task.isCancelled
        } catch {
            return false
        }
    }
    #endif
}

@MainActor
private final class MacIconFixture {
    struct Rendering {
        let rows: [CGRect]
        let list: NSBitmapImageRep
        let detail: NSBitmapImageRep
    }

    let login = TestFixtures.login(
        id: "one", name: "Atlas", username: "Demo", password: nil, uri: "https://hit.invalid"
    )
    let missing = TestFixtures.login(
        id: "two", name: "Pine", username: "Preview", password: nil, uri: "https://miss.invalid"
    )
    let note = TestFixtures.secureNote(id: "note", name: "Memo", notes: nil)
    let credential = TestFixtures.login(
        id: "credential", name: "Key", username: nil, password: nil, uri: "https://hit.invalid", isApiCredential: true
    )
    let harness = TestStoreHarness.make()
    var store: VaultStore { harness.store }
    var serveIcon = true
    var delay: AsyncStream<Void>?
    private let defaultsName: String
    private let defaults: UserDefaults
    private let origin: String
    private let digest: String?
    private let list = MacIconFixture.window(width: 320, height: 128)
    private let header = MacIconFixture.window(width: 560, height: 84)
    private var hits = 0
    private var misses = 0
    private var pending = 0
    private var verifiedLiveFallback = false

    init(port: UInt16? = nil, digest: String? = nil) throws {
        let name = "io.damao.realcoffee.icon-tests.\(UUID().uuidString)"
        defaultsName = name
        defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        origin = port.map { "http://localhost:\($0)" } ?? "https://vault.invalid"
        self.digest = digest
    }

    func signIn() async throws {
        harness.engine.storedItems = [login, missing, note, credential]
        _ = try await store.signIn(
            baseUrl: origin, email: "icons@example.invalid", masterPassword: harness.engine.expectedMasterPassword
        )
        harness.engine.websiteIconAccount = try store.keychainStore.loadAccountMetadata()
        XCTAssertTrue(store.showWebsiteIcons)
        XCTAssertNil(store.websiteIconTarget(for: note))
        XCTAssertNil(store.websiteIconTarget(for: credential))
        store.websiteIcons = WebsiteIconLoader(
            directory: harness.tempDir.appendingPathComponent("Icons"), now: { .now }
        ) { [weak self] url in
            await self?.fetch(url)
        }
    }

    func close() {
        for window in [list, header] {
            window.contentView = nil
            window.close()
        }
        store.showWebsiteIcons = false
        defaults.removePersistentDomain(forName: defaultsName)
        harness.cleanup()
    }

    private func fetch(_ url: URL) async -> Data? {
        let hit = url.absoluteString == "\(origin)/icons/hit.invalid/icon.png"
        guard store.showWebsiteIcons, hit || url.absoluteString == "\(origin)/icons/miss.invalid/icon.png" else {
            XCTFail("Unexpected icon request")
            return nil
        }
        if hit {
            hits += 1
        } else {
            misses += 1
        }
        pending += 1
        defer { pending -= 1 }
        #if DEBUG && MAC_WEBSITE_ICON_REVIEW
        if let digest {
            guard origin.hasPrefix("http://localhost:"), let data = await WebsiteIconHTTP.fetch(url) else {
                XCTFail("Missing live icon response")
                return nil
            }
            let expected = hit ? digest : WebsiteIconLoader.vaultwardenFallbackDigest
            guard WebsiteIconRequest.digest(data) == expected else {
                XCTFail("Unexpected icon response")
                return nil
            }
            if !hit { verifiedLiveFallback = true }
            return data
        }
        #endif
        guard hit, serveIcon else { return nil }
        if let delay {
            for await _ in delay { break }
        }
        guard let context = CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(red: 1, green: 0.5, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private static func window(width: CGFloat, height: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.animationBehavior = .none
        return window
    }

    func loadMissingIcon() async throws {
        let version = try XCTUnwrap(store.itemVersion(matching: missing))
        let icon = await store.websiteIcon(for: version)
        guard icon == nil, hits == 0, misses == 1, pending == 0,
              digest == nil || verifiedLiveFallback else {
            XCTFail("Expected the missing icon request to finish before opening the list")
            throw CancellationError()
        }
    }

    func open() throws {
        try openList()
        try openDetail()
    }

    private func openList() throws {
        let model = VaultSplitViewModel(userDefaults: defaults)
        model.selectedSection = .logins
        let displayed = model.filteredItems(in: store)
        guard displayed.map(\.id) == [login.id, missing.id] else {
            XCTFail("Unexpected synthetic list")
            throw CancellationError()
        }
        let rows = VaultItemList(store: store, splitViewModel: model, displayed: displayed)
        list.contentView = NSHostingView(rootView: rows.tint(.blue).frame(width: 320, height: 128))
        list.orderFrontRegardless()
    }

    private func openDetail() throws {
        let detail = VaultSplitViewModel(userDefaults: defaults)
        detail.selectedItemId = login.id
        let access = try XCTUnwrap(VaultDetailAccess(store: store, model: detail, item: login))
        let heading = ItemDetailHeader(
            store: store, splitViewModel: detail, item: login, deletion: PermanentDeletion()
        )
        .environment(\.vaultDetailAccess, access)
        .tint(.blue)
        .padding(.horizontal, 16)
        .frame(width: 560, height: 84)
        .background(.white)
        header.contentView = NSHostingView(rootView: heading)
        header.orderFrontRegardless()
    }

    func exerciseListThenDetail() async throws -> Rendering {
        try openList()
        try await waitForRequests(1)
        try openDetail()
        return try await verifyIcons()
    }

    func verifyIcons() async throws -> Rendering {
        try await waitForRequests(1)
        let version = try XCTUnwrap(store.itemVersion(matching: missing))
        let fallback = await store.websiteIcon(for: version)
        XCTAssertNil(fallback)
        XCTAssertEqual(misses, 1)
        let initial = try await render(expectingIcon: true)
        store.showWebsiteIcons = false
        XCTAssertNil(store.websiteIconTarget(for: login))
        let disabled = try await render(expectingIcon: false, attempts: 1)
        XCTAssertEqual(initial.rows, disabled.rows)
        try open()
        let reopened = try await render(expectingIcon: false)
        XCTAssertEqual(initial.rows, reopened.rows)
        try await waitForRequests(1)
        return initial
    }

    func waitForRequests(_ count: Int, pending: Int = 0) async throws {
        for _ in 0..<100 {
            if hits == count && misses == count && self.pending == pending { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Expected exactly one hit and one miss per icon generation")
        throw CancellationError()
    }

    private func table(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView { return table }
        for child in view.subviews {
            if let table = table(in: child) { return table }
        }
        return nil
    }

    func render(expectingIcon: Bool, attempts: Int = 100) async throws -> Rendering {
        let rows = try XCTUnwrap(list.contentView)
        let heading = try XCTUnwrap(header.contentView)
        for _ in 0..<attempts {
            try await Task.sleep(for: .milliseconds(75))
            rows.layoutSubtreeIfNeeded()
            heading.layoutSubtreeIfNeeded()
            guard let table = table(in: rows), table.numberOfRows == 2 else { continue }
            let frames = (0..<2).map { rows.convert(table.rect(ofRow: $0), from: table) }
            guard frames.allSatisfy({ rows.bounds.contains($0) && (26...60).contains($0.height) }) else { continue }
            let listImage = try capture(rows, size: CGSize(width: 320, height: 128))
            let detailImage = try capture(heading, size: CGSize(width: 560, height: 84))
            if try matches(listImage, in: rows, rect: frames[0], icon: expectingIcon),
               try matches(listImage, in: rows, rect: frames[1], icon: false),
               try matches(detailImage, in: heading, rect: heading.bounds, icon: expectingIcon) {
                return Rendering(rows: frames, list: listImage, detail: detailImage)
            }
        }
        XCTFail("Unexpected list or detail website icon, glyph or layout")
        throw CancellationError()
    }

    private func capture(_ view: NSView, size: CGSize) throws -> NSBitmapImageRep {
        guard view.bounds.size == size else {
            XCTFail("Unexpected synthetic crop size")
            throw CancellationError()
        }
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    private func matches(_ bitmap: NSBitmapImageRep, in view: NSView, rect: CGRect, icon: Bool) throws -> Bool {
        let scale = CGFloat(bitmap.pixelsWide) / view.bounds.width
        let y = view.isFlipped ? rect.minY : view.bounds.maxY - rect.maxY
        let strip = CGRect(x: rect.minX * scale, y: y * scale, width: 52 * scale, height: rect.height * scale)
        let image = try XCTUnwrap(bitmap.cgImage?.cropping(to: strip))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        }
        var orange = 0
        var blue = 0
        for start in stride(from: 0, to: bytes.count, by: 4) {
            let red = bytes[start]
            let green = bytes[start + 1]
            let blueChannel = bytes[start + 2]
            if red > 195, green > 60, green < 190, blueChannel < 85 { orange += 1 }
            if red < 105, green < 185, blueChannel > 190 { blue += 1 }
        }
        return icon ? orange >= 5 && blue == 0 : orange == 0 && blue >= 12
    }
}
