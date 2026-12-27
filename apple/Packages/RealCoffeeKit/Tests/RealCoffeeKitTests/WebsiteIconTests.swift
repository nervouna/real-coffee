import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import RealCoffeeKit

private let iconPNG = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
)!

private func login(_ id: String, _ addresses: String...) -> FfiVaultItem {
    let login = FfiVaultLogin(
        username: nil,
        password: nil,
        totp: nil,
        uris: addresses.map { FfiVaultLoginUri(uri: $0, matchType: nil) },
        passwordRevisionDate: nil,
        fido2Credentials: []
    )
    return FfiVaultItem(
        id: id, organizationId: nil, folderId: nil, cipherType: .login, name: id,
        notes: nil, favorite: false, reprompt: nil, fields: [], login: login, secureNote: nil,
        card: nil, identity: nil, sshKey: nil, passwordHistory: [], collectionIds: [],
        revisionDate: nil, creationDate: nil, deletedDate: nil
    )
}

@MainActor
private final class IconServer {
    var requests: [URL] = []
    var gate: AsyncGate?
    var data: Data? = iconPNG

    func fetch(_ url: URL) async -> Data? {
        requests.append(url)
        await gate?.wait()
        return data
    }
}

@MainActor
private struct IconFixture {
    let shared = SharedStoreFixture()
    let server = IconServer()
    let clock = ManualClock(origin: Date(timeIntervalSince1970: 1_800_000_000))
    let engine = MockVaultEngine()
    let store: VaultStore
    let directory: URL

    init(_ items: [FfiVaultItem], notifier: InProcessCrossProcessNotifier? = nil) {
        engine.storedItems = items
        store = shared.makeStore(engine: engine, notifier: notifier)
        directory = shared.tempDir.appendingPathComponent("Icons", isDirectory: true)
        restartLoader()
    }

    func restartLoader(fallback: String = WebsiteIconLoader.vaultwardenFallbackDigest) {
        store.websiteIcons = WebsiteIconLoader(
            directory: directory, now: clock.vaultStoreClock.now, fallbackDigest: fallback, fetch: server.fetch
        )
    }
}

@Suite
struct WebsiteIconTests {
    @Test
    func onlyTheFirstEligibleDNSHostIsSentToTheVaultOrigin() throws {
        let account = KeychainAccountMetadata(
            baseUrl: "https://vault.example:8443/prefix/", email: "alice@example.com", deviceId: "one"
        )
        let rejected = [
            "http://localhost", "https://test.localhost", "https://printer",
            "http://127.0.0.1", "http://127.1", "http://127.0.0.0x1",
            "http://[::1]", "http://[2001:db8::abcd]", "http://2130706433",
            "androidapp://com.example.app", "iosapp://com.example.app", "ftp://files.example",
            "https://.example", "https://x..example", "https://-x.example",
            "https://x-.example", "https://x_y.example", "https://host%2Fpart.example",
            "https://\(String(repeating: "a", count: 64)).example", "login.example"
        ]
        for uri in rejected {
            let item = login("one", uri)
            #expect(WebsiteIconRequest(item: item, account: account) == nil)
        }
        let item = login(
            "two", "https://[::1]", "http://user:ignored@Example.COM:8080/some/path?query#fragment",
            "https://other.example"
        )
        let request = try #require(WebsiteIconRequest(item: item, account: account))
        #expect(request.url.absoluteString == "https://vault.example:8443/prefix/icons/example.com/icon.png")
        let international = login("three", "https://xn--bcher-kva.example.")
        let normalized = try #require(WebsiteIconRequest(item: international, account: account))
        #expect(normalized.url.path == "/prefix/icons/xn--bcher-kva.example/icon.png")
        var other = item
        other.cipherType = .card
        #expect(WebsiteIconRequest(item: other, account: account) == nil)
        for base in ["https://user@vault.example", "https://vault.example/?query", "http://vault.example"] {
            let invalid = KeychainAccountMetadata(baseUrl: base, email: account.email, deviceId: "one")
            #expect(WebsiteIconRequest(item: item, account: invalid) == nil)
        }
    }

    @Test
    func keysArePrivateAndScopedToBothAccountAndServer() throws {
        let item = login("one", "https://login.example")
        func key(_ server: String, _ email: String) throws -> String {
            let account = KeychainAccountMetadata(baseUrl: server, email: email, deviceId: "one")
            return try #require(WebsiteIconRequest(item: item, account: account)).key
        }
        let first = try key("https://vault.example", "alice")
        #expect(first.count == 64 && first.allSatisfy(\.isHexDigit))
        #expect(try key("https://vault.example", "bob") != first)
        #expect(try key("https://vault.example/other", "alice") != first)
        #expect(try key("https://other.example", "alice") != first)
    }

    @Test
    func transportRejectsCredentialsRedirectsAndUnboundedBodies() async throws {
        let configuration = WebsiteIconHTTP.configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        let url = try #require(URL(string: "https://vault.example/icons/login.example/icon.png"))
        let other = try #require(URL(string: "https://other.example/icon.png"))
        let redirect = try #require(HTTPURLResponse(
            url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": other.absoluteString]
        ))
        let delegate = WebsiteIconHTTP()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let next = await delegate.urlSession(
            session, task: session.dataTask(with: url),
            willPerformHTTPRedirection: redirect, newRequest: URLRequest(url: other)
        )
        #expect(next == nil)

        func body(_ responseURL: URL, _ status: Int, _ mime: String, _ size: Int?, count: Int) async throws -> Data? {
            var headers = ["Content-Type": mime]
            if let size { headers["Content-Length"] = String(size) }
            let response = try #require(HTTPURLResponse(
                url: responseURL, statusCode: status, httpVersion: nil, headerFields: headers
            ))
            let bytes = AsyncStream<UInt8> { stream in
                for _ in 0..<count { stream.yield(1) }
                stream.finish()
            }
            return try await WebsiteIconHTTP.body(bytes, response: response, for: url)
        }

        #expect(try await body(url, 200, "image/png", 2, count: 2) == Data([1, 1]))
        #expect(try await body(other, 200, "image/png", 2, count: 2) == nil)
        #expect(try await body(url, 302, "image/png", 2, count: 2) == nil)
        #expect(try await body(url, 200, "text/html", 2, count: 2) == nil)
        #expect(try await body(url, 200, "image/png, text/html", 2, count: 2) == nil)
        #expect(try await body(url, 200, "image/svg+xml", 2, count: 2) == nil)
        #expect(try await body(url, 200, "image/png", 3, count: 2) == nil)
        let overLimit = WebsiteIconHTTP.byteLimit + 1
        #expect(try await body(url, 200, "image/png", overLimit, count: 2) == nil)
        #expect(try await body(url, 200, "image/png", nil, count: overLimit) == nil)
    }

    @Test
    @MainActor
    func staleAndReplacedItemsCannotRequestOrPublishAnIcon() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.shared.signIn(store)
        let replacement = login("one", "https://replacement.example")
        #expect(await store.websiteIcon(for: replacement) == nil)
        #expect(fixture.server.requests.isEmpty)
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let task = Task { await store.websiteIcon(for: item) }
        _ = try await eventually { gate.waitingCount == 1 ? true : nil }
        fixture.engine.storedItems = [replacement]
        try store.reloadItemsFromSharedStorage()
        gate.open()
        #expect(await task.value == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: item) == nil)
        #expect(fixture.server.requests.count == 1)
    }

    @Test
    @MainActor
    func cachedImagesAreClearedByDisablingAndSigningOut() async throws {
        let item = login("one", "https://login.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        #expect(store.showWebsiteIcons)
        #expect(await store.websiteIcon(for: item) == nil)
        try await fixture.shared.signIn(store)
        #expect(await store.websiteIcon(for: item) != nil)
        #expect(await store.websiteIcon(for: item) != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(files.count == 1)
        #expect(files.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
        fixture.restartLoader()
        #expect(await store.websiteIcon(for: item) != nil)
        #expect(fixture.server.requests.count == 1)

        store.showWebsiteIcons = false
        #expect(!fixture.shared.makeStore().showWebsiteIcons)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: item) == nil)
        #expect(fixture.server.requests.count == 1)
        store.showWebsiteIcons = true
        #expect(await store.websiteIcon(for: item) != nil)
        #expect(fixture.server.requests.count == 2)
        try await store.signOut()
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: item) == nil)
    }

    @Test
    @MainActor
    func missingInvalidAndFallbackIconsStayNegativeForOneDayAcrossRestarts() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        try await fixture.shared.signIn(fixture.store)
        let syntheticFallback = SHA256.hash(data: iconPNG).map { String(format: "%02x", $0) }.joined()
        for response in [nil, Data("invalid".utf8), iconPNG] {
            fixture.restartLoader(fallback: syntheticFallback)
            fixture.server.data = response
            let initial = fixture.server.requests.count
            #expect(await fixture.store.websiteIcon(for: item) == nil)
            #expect(await fixture.store.websiteIcon(for: item) == nil)
            fixture.clock.advance(by: .seconds(86_399))
            fixture.restartLoader(fallback: syntheticFallback)
            #expect(await fixture.store.websiteIcon(for: item) == nil)
            #expect(fixture.server.requests.count == initial + 1)
            fixture.clock.advance(by: .seconds(1))
        }
        fixture.server.data = iconPNG
        fixture.restartLoader()
        #expect(await fixture.store.websiteIcon(for: item) != nil)
        #expect(fixture.server.requests.count == 4)
    }

    @Test
    @MainActor
    func concurrentLoadsShareARequestAndRespectTheActiveLimit() async throws {
        let items = (0..<9).map { login("\($0)", "https://site\($0).example") }
        let fixture = IconFixture(items)
        defer { fixture.shared.tearDown() }
        try await fixture.shared.signIn(fixture.store)
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let work = (items + items).map { item in
            Task { await fixture.store.websiteIcon(for: item) }
        }
        _ = try await eventually { gate.waitingCount >= 4 ? true : nil }
        #expect(gate.waitingCount == 4)
        gate.open()
        for task in work {
            #expect(await task.value != nil)
        }
        #expect(fixture.server.requests.count == items.count)
    }

    @Test
    @MainActor
    func invalidationDiscardsLateResponsesAndPreventsQueuedRequests() async throws {
        enum Change: CaseIterable {
            case disable, signOut, lock, switchAccount, sharedPreference
        }
        for change in Change.allCases {
            let items = (0..<6).map { login("\($0)", "https://site\($0).example") }
            let notifier = InProcessCrossProcessNotifier()
            let fixture = IconFixture(items, notifier: notifier)
            defer { fixture.shared.tearDown() }
            let store = fixture.store
            try await fixture.shared.signIn(store)
            let gate = AsyncGate()
            fixture.server.gate = gate
            defer { gate.open() }
            let work = items.map { item in Task { await store.websiteIcon(for: item) } }
            _ = try await eventually { gate.waitingCount >= 4 ? true : nil }
            switch change {
            case .disable:
                store.showWebsiteIcons = false
                store.showWebsiteIcons = true
            case .signOut:
                try await store.signOut()
                fixture.engine.storedItems = items
                try await fixture.shared.signIn(store)
            case .lock:
                try await store.lock()
                try await store.unlockWithPassword(fixture.engine.expectedMasterPassword)
            case .switchAccount:
                _ = try await store.signIn(
                    baseUrl: "https://other-vault.example",
                    email: "bob@example.com",
                    masterPassword: fixture.engine.expectedMasterPassword
                )
            case .sharedPreference:
                let peer = fixture.shared.makeStore(notifier: notifier)
                peer.showWebsiteIcons = false
                #expect(!store.showWebsiteIcons)
                peer.showWebsiteIcons = true
            }
            gate.open()
            for task in work {
                #expect(await task.value == nil)
            }
            #expect(fixture.server.requests.count == 4)
            #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
            #expect(await store.websiteIcon(for: items[0]) != nil)
            #expect(fixture.server.requests.count == 5)
        }
    }
}
