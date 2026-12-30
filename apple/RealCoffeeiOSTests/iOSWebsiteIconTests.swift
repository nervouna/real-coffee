import SwiftUI
import XCTest
@testable import RealCoffeeKit
@testable import RealCoffeeiOS

final class iOSWebsiteIconTests: XCTestCase {
    @MainActor
    func testCachedIconAndMissingIconKeepTheRowsStableWhileDisabled() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let version = try XCTUnwrap(fixture.store.itemVersion(matching: fixture.login))
        let cached = await fixture.store.websiteIcon(for: version)
        XCTAssertNotNil(cached)
        _ = try await fixture.exercise()
    }

    @MainActor
    func testListLoadsTheLoginIconAfterTheMissingIconRequestFinishes() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        try await fixture.loadMissingIcon()
        _ = try await fixture.exercise()
    }

    @MainActor
    func testAnOffOnPairBeforeTheNextFrameCannotReviveAnIcon() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let store = fixture.store
        let first = try XCTUnwrap(store.websiteIconTarget(for: fixture.login))
        fixture.openList()
        let initial = try await fixture.rows(expectingIcon: true)
        try await fixture.waitForRequests(1)
        fixture.serveIcon = false
        store.showWebsiteIcons = false
        XCTAssertNil(store.websiteIconTarget(for: fixture.login))
        store.showWebsiteIcons = true
        let next = try XCTUnwrap(store.websiteIconTarget(for: fixture.login))
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(first.version, next.version)
        XCTAssertFalse(store.websiteIconReady(for: first))
        let fallback = try await fixture.rows(expectingIcon: false)
        XCTAssertEqual(initial, fallback)
        try await fixture.waitForRequests(2)
        XCTAssertTrue(store.websiteIconReady(for: next))
    }

    @MainActor
    func testAResponseCannotReplaceTheGlyphOfASupersedingRow() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        fixture.delay = wait
        fixture.openList()
        try await fixture.waitForRequests(1, pending: 1)
        let placeholder = try await fixture.rows(expectingIcon: false)
        fixture.harness.engine.storedItems[0].login?.uris = []
        try fixture.store.reloadItemsFromSharedStorage()
        release.finish()
        try await fixture.waitForRequests(1)
        let replacement = try await fixture.rows(expectingIcon: false)
        XCTAssertEqual(placeholder, replacement)
        XCTAssertNil(fixture.store.websiteIconTarget(for: fixture.login))
    }

    @MainActor
    func testRowsStartLoadingOnceAnUnrelatedWriteSettles() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let (signal, started) = AsyncStream<Bool>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.harness.engine.beforeSoftDelete = {
            started.yield(true)
            guard release.wait(timeout: .now() + 30) == .success else { throw POSIXError(.ETIMEDOUT) }
        }
        let write = Task {
            defer { started.finish() }
            try await fixture.store.softDeleteItem(id: fixture.note.id)
        }
        var iterator = signal.makeAsyncIterator()
        let held = await iterator.next()
        XCTAssertTrue(held == true)
        do {
            fixture.openList()
            _ = try await fixture.rows(expectingIcon: false)
            try await fixture.waitForRequests(0)
        } catch {
            release.signal()
            _ = await write.result
            throw error
        }
        release.signal()
        try await write.value
        _ = try await fixture.rows(expectingIcon: true)
        try await fixture.waitForRequests(1)
    }

    @MainActor
    func testIconsBelongToAnExactLoginAndSession() async throws {
        let fixture = try WebsiteIconFixture()
        defer { fixture.close() }
        try await fixture.signIn()
        let store = fixture.store
        let engine = fixture.harness.engine
        let item = fixture.login
        let original = try XCTUnwrap(store.websiteIconTarget(for: item))
        let other = try WebsiteIconFixture()
        defer { other.close() }
        try await other.signIn()
        XCTAssertEqual(store.sessionEpoch, other.store.sessionEpoch)
        XCTAssertFalse(other.store.websiteIconReady(for: original))
        XCTAssertNil(store.websiteIconTarget(for: fixture.note))
        XCTAssertNil(store.websiteIconTarget(for: fixture.credential))
        engine.storedItems.reverse()
        try store.reloadItemsFromSharedStorage()
        XCTAssertEqual(store.websiteIconTarget(for: item), original)
        engine.storedItems.removeAll { $0.id == item.id }
        try store.reloadItemsFromSharedStorage()
        XCTAssertNil(store.websiteIconTarget(for: item))
        engine.storedItems.append(item)
        try store.reloadItemsFromSharedStorage()
        let replacement = try XCTUnwrap(store.websiteIconTarget(for: item))
        XCTAssertNotEqual(replacement, original)
        XCTAssertFalse(store.websiteIconReady(for: original))
        try await store.lock()
        XCTAssertFalse(store.websiteIconReady(for: replacement))
        XCTAssertNil(store.websiteIconTarget(for: item))
        try await store.unlockWithPassword(engine.expectedMasterPassword)
        let unlocked = try XCTUnwrap(store.websiteIconTarget(for: item))
        XCTAssertNotEqual(unlocked, replacement)
        try await store.signOut()
        XCTAssertNil(store.websiteIconTarget(for: item))
        XCTAssertFalse(store.websiteIconReady(for: unlocked))
    }

    #if DEBUG && WEBSITE_ICON_REVIEW && targetEnvironment(simulator)
    @MainActor
    func testVaultwardenIconsInListAndDetail() async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try XCTUnwrap(environment["RC_ICON_PORT"].flatMap(UInt16.init))
        guard port >= 1024, let digest = environment["RC_ICON_DIGEST"], digest.count == 64 else {
            return XCTFail("Missing disposable icon server")
        }
        let fixture = try WebsiteIconFixture(port: port, digest: digest)
        defer { fixture.close() }
        try await fixture.signIn()
        print("Website icon fixture readiness")
        guard await Self.iconServiceIsReady(port: port) else {
            return XCTFail("Disposable icon readiness failed")
        }
        print("Website icon fixture phase 1")
        try await fixture.loadMissingIcon()
        print("Website icon fixture phase 2")
        let images = try await fixture.exercise()
        for (name, image) in [("list", images.list), ("detail", images.detail)] {
            let data = try XCTUnwrap(image.pngData())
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
private final class WebsiteIconFixture {
    let harness: iOSTestStoreHarness
    let login = iOSTestFixtures.login(
        id: "one", name: "Atlas", username: "Demo", password: nil, uri: "https://hit.invalid"
    )
    let missing = iOSTestFixtures.login(
        id: "two", name: "Pine", username: "Preview", password: nil, uri: "https://miss.invalid"
    )
    let note = iOSTestFixtures.secureNote(id: "note", name: "Memo", notes: nil)
    let credential = iOSTestFixtures.login(
        id: "credential", name: "Key", username: nil, password: nil, uri: "https://hit.invalid", isApiCredential: true
    )
    let window: UIWindow
    let origin: String
    let digest: String?
    var store: VaultStore { harness.store }
    var serveIcon = true
    var delay: AsyncStream<Void>?
    private var hits = 0
    private var misses = 0
    private var inFlight = 0
    private var verifiedLiveFallback = false

    init(port: UInt16? = nil, digest: String? = nil) throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        window = UIWindow(windowScene: try XCTUnwrap(scenes.first))
        harness = iOSTestStoreHarness.make()
        origin = port.map { "http://localhost:\($0)" } ?? "https://vault.invalid"
        self.digest = digest
        window.overrideUserInterfaceStyle = .light
        window.tintColor = .systemBlue
    }

    func signIn() async throws {
        harness.engine.storedItems = [login, missing, note, credential]
        _ = try await store.signIn(
            baseUrl: origin, email: "icons@example.invalid", masterPassword: harness.engine.expectedMasterPassword
        )
        harness.engine.websiteIconAccount = try store.keychainStore.loadAccountMetadata()
        XCTAssertTrue(store.showWebsiteIcons)
        store.websiteIcons = WebsiteIconLoader(
            directory: harness.tempDir.appendingPathComponent("Icons"), now: { .now }
        ) { [weak self] url in
            await self?.fetch(url)
        }
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        store.showWebsiteIcons = false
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
        inFlight += 1
        defer { inFlight -= 1 }
        #if DEBUG && WEBSITE_ICON_REVIEW && targetEnvironment(simulator)
        if let digest {
            guard origin.hasPrefix("http://localhost:"), let data = await WebsiteIconHTTP.fetch(url) else {
                XCTFail("Missing live response")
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
        return UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
    }

    func loadMissingIcon() async throws {
        let version = try XCTUnwrap(store.itemVersion(matching: missing))
        let icon = await store.websiteIcon(for: version)
        guard icon == nil, hits == 0, misses == 1, inFlight == 0,
              digest == nil || verifiedLiveFallback else {
            XCTFail("Expected the missing icon request to finish before opening the list")
            throw CancellationError()
        }
    }

    func openList() {
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.selectedSection = .logins
        XCTAssertTrue(model.filteredItems(in: store).map(\.id) == [login.id, missing.id])
        let list = iOSVaultListView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: store, userDefaults: harness.userDefaults),
            selectedTab: .constant(.vault)
        )
        window.rootViewController = UIHostingController(rootView: list)
        window.isHidden = false
    }

    private func openDetail() {
        let model = VaultSplitViewModel(userDefaults: harness.userDefaults)
        model.openItemDetail(id: login.id)
        let detail = iOSItemDetailContainerView(
            store: store, splitViewModel: model, clipboardBanner: ClipboardBannerController(), itemId: login.id
        )
        window.rootViewController = UIHostingController(rootView: detail)
    }

    func exercise() async throws -> (list: UIImage, detail: UIImage) {
        openList()
        let initial = try await rows(expectingIcon: true)
        try await waitForRequests(1)
        let missingVersion = try XCTUnwrap(store.itemVersion(matching: missing))
        let fallback = await store.websiteIcon(for: missingVersion)
        XCTAssertNil(fallback)
        XCTAssertEqual(misses, 1)
        let list = try render(initial[0].union(initial[1]))
        openDetail()
        let detail = try await header(expectingIcon: true)
        XCTAssertEqual(hits, 1)
        XCTAssertEqual(misses, 1)
        store.showWebsiteIcons = false
        _ = try await header(expectingIcon: false)
        openList()
        let disabled = try await rows(expectingIcon: false)
        XCTAssertEqual(initial.map(\.size), disabled.map(\.size))
        XCTAssertEqual(hits, 1)
        XCTAssertEqual(misses, 1)
        return (list, detail)
    }

    func waitForRequests(_ count: Int, pending: Int = 0) async throws {
        for _ in 0..<100 {
            if hits == count && misses == count && inFlight == pending { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Expected exactly one hit and one miss per icon generation")
        throw CancellationError()
    }

    private func cellFrames(in view: UIView) -> [CGRect]? {
        if let collection = view as? UICollectionView {
            for section in 0..<collection.numberOfSections where collection.numberOfItems(inSection: section) == 2 {
                let frames = (0..<2).compactMap { item -> CGRect? in
                    let index = IndexPath(item: item, section: section)
                    guard let cell = collection.cellForItem(at: index) else { return nil }
                    return cell.convert(cell.bounds, to: window)
                }
                if frames.count == 2 { return frames }
            }
        }
        for child in view.subviews {
            if let frames = cellFrames(in: child) { return frames }
        }
        return nil
    }

    func rows(expectingIcon: Bool) async throws -> [CGRect] {
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            guard let frames = cellFrames(in: window), frames.allSatisfy({ window.bounds.contains($0) }),
                  frames[0].height > 32, frames[0].height < 100,
                  abs(frames[0].maxY - frames[1].minY) < 2 else { continue }
            if try hasMark(in: frames[0], icon: expectingIcon), try hasMark(in: frames[1], icon: false) {
                return frames
            }
        }
        XCTFail("Unexpected website icon or fallback glyph in the real list")
        throw CancellationError()
    }

    private func header(expectingIcon: Bool) async throws -> UIImage {
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            window.layoutIfNeeded()
            let view = try XCTUnwrap(window.rootViewController?.view)
            let bounds = view.convert(view.safeAreaLayoutGuide.layoutFrame, to: window)
            let rect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 84)
            if try hasMark(in: rect, icon: expectingIcon) { return try render(rect) }
        }
        XCTFail("Unexpected website icon or fallback glyph in the detail heading")
        throw CancellationError()
    }

    private func render(_ rect: CGRect) throws -> UIImage {
        guard window.bounds.contains(rect), rect.height <= 200, rect.width >= 48 else {
            XCTFail("Not a synthetic row or header")
            throw CancellationError()
        }
        return UIGraphicsImageRenderer(bounds: rect).image { _ in
            XCTAssertTrue(window.drawHierarchy(in: window.bounds, afterScreenUpdates: true))
        }
    }

    private func hasMark(in rect: CGRect, icon: Bool) throws -> Bool {
        let strip = CGRect(x: rect.minX, y: rect.minY, width: min(64, rect.width), height: rect.height)
        let image = try XCTUnwrap(try render(strip).cgImage)
        let count = image.width * image.height
        var bytes = [UInt8](repeating: 0, count: count * 4)
        try bytes.withUnsafeMutableBytes { pixels in
            let context = try XCTUnwrap(CGContext(
                data: pixels.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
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
        return icon ? orange >= 8 : orange == 0 && blue >= 20
    }
}
