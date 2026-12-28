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

    func signIn() async throws {
        try await shared.signIn(store)
        let metadata = try store.keychainStore.loadAccountMetadata()
        engine.websiteIconAccount = try #require(metadata)
    }

    func begin(_ item: FfiVaultItem) async throws -> Task<CGImage?, Never> {
        let current = store.itemVersion(matching: item)
        let version = try #require(current)
        let task = Task { await store.websiteIcon(for: version) }
        _ = try await eventually { store.websiteIcons.hasWaiter(for: version) ? true : nil }
        return task
    }

    func replaceItems(_ items: [FfiVaultItem]) throws {
        engine.storedItems = items
        try store.reloadItemsFromSharedStorage()
    }

    func cachedFileCount() throws -> Int {
        guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).count
    }
}

@Suite
struct WebsiteIconTests {
    @Test
    func onlyTheFirstEligibleDNSHostIsSentToTheVaultOrigin() throws {
        func address(_ item: FfiVaultItem, _ account: KeychainAccountMetadata) -> WebsiteIconRequest? {
            WebsiteIconRequest(item: item, account: account, userID: "user-1", generation: "initial")
        }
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
            #expect(address(item, account) == nil)
        }
        let item = login(
            "two", "https://[::1]", "http://user:ignored@Example.COM:8080/some/path?query#fragment",
            "https://other.example"
        )
        let request = try #require(address(item, account))
        #expect(request.url.absoluteString == "https://vault.example:8443/prefix/icons/example.com/icon.png")
        let international = login("three", "https://xn--bcher-kva.example.")
        let normalized = try #require(address(international, account))
        #expect(normalized.url.path == "/prefix/icons/xn--bcher-kva.example/icon.png")
        var other = item
        other.cipherType = .card
        #expect(address(other, account) == nil)
        for base in ["https://user@vault.example", "https://vault.example/?query", "http://vault.example"] {
            let invalid = KeychainAccountMetadata(baseUrl: base, email: account.email, deviceId: "one")
            #expect(address(item, invalid) == nil)
        }
    }

    @Test
    func keysArePrivateAndScopedToBothAccountAndServer() throws {
        let item = login("one", "https://login.example")
        func key(_ server: String, _ email: String, userID: String = "user-1") throws -> String {
            let account = KeychainAccountMetadata(baseUrl: server, email: email, deviceId: "one")
            let request = WebsiteIconRequest(item: item, account: account, userID: userID, generation: "initial")
            return try #require(request).key
        }
        let first = try key("https://vault.example", "alice")
        #expect(first.count == 64 && first.allSatisfy(\.isHexDigit))
        #expect(try key("https://vault.example", "bob") != first)
        #expect(try key("https://vault.example", "alice", userID: "user-2") != first)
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
        try await fixture.signIn()
        let replacement = login("one", "https://replacement.example")
        #expect(await store.websiteIcon(for: store.itemVersion(matching: replacement)) == nil)
        #expect(fixture.server.requests.isEmpty)
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let version = try #require(store.itemVersion(matching: item))
        let task = Task { await store.websiteIcon(for: version) }
        _ = try await eventually { gate.waitingCount == 1 ? true : nil }
        fixture.engine.storedItems = [replacement]
        try store.reloadItemsFromSharedStorage()
        gate.open()
        #expect(await task.value == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) == nil)
        #expect(fixture.server.requests.count == 1)
    }

    @Test
    @MainActor
    func twoRefreshesCannotReviveAnIconLookupForThePreviousItemVersion() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.signIn()
        let first = try #require(store.itemVersion(matching: item))
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let original = Task { await store.websiteIcon(for: first) }
        _ = try await eventually { gate.waitingCount == 1 ? true : nil }
        var replacement = item
        replacement.login?.username = "updated"
        fixture.engine.serverItems = [replacement]
        #expect(try await store.refreshIfChanged())
        fixture.engine.serverItems = [item]
        #expect(try await store.refreshIfChanged())
        let restored = try #require(store.itemVersion(matching: item))
        #expect(first != restored)
        #expect(await store.websiteIcon(for: first) == nil)
        let fresh = Task { await store.websiteIcon(for: restored) }
        _ = try await eventually { gate.waitingCount == 2 ? true : nil }
        gate.open()
        #expect(await original.value == nil)
        #expect(await fresh.value != nil)
        #expect(fixture.server.requests.count == 2)
    }

    @Test
    @MainActor
    func aVersionFromAnotherStoreOrAnEarlierSessionCannotStartAnIconRequest() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        let other = IconFixture([item])
        defer {
            fixture.shared.tearDown()
            other.shared.tearDown()
        }
        try await fixture.signIn()
        try await other.signIn()
        let store = fixture.store
        let version = try #require(store.itemVersion(matching: item))
        #expect(store.sessionEpoch == other.store.sessionEpoch)
        #expect(await other.store.websiteIcon(for: version) == nil)
        #expect(other.server.requests.isEmpty)
        try await store.bootstrap()
        #expect(store.itemVersion(matching: item) != version)
        #expect(await store.websiteIcon(for: version) == nil)
        fixture.engine.storedItems = [item, item]
        try store.reloadItemsFromSharedStorage()
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) == nil)
        #expect(fixture.server.requests.isEmpty)
    }

    @Test
    @MainActor
    func unpublishedChangesBlockRequestsAndUnrelatedRefreshesPreserveThem() async throws {
        let item = login("one", "https://site.example")
        let other = login("two", "https://other.example")
        let fixture = IconFixture([item, other])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.signIn()
        let version = try #require(store.itemVersion(matching: item))
        fixture.engine.peerVersion = 2
        #expect(await store.websiteIcon(for: version) == nil)
        fixture.engine.peerVersion = nil
        try store.reloadItemsFromSharedStorage()
        #expect(await store.websiteIcon(for: version) == nil)
        #expect(fixture.server.requests.isEmpty)
        fixture.engine.peerVersion = 3
        try store.reloadItemsFromSharedStorage()
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let active = Task { await store.websiteIcon(for: version) }
        _ = try await eventually { gate.waitingCount == 1 ? true : nil }
        var changed = other
        changed.name = "Other"
        fixture.engine.serverItems = [changed, item]
        #expect(try await store.refreshIfChanged())
        #expect(store.itemVersion(matching: item) == version)
        gate.open()
        #expect(await active.value != nil)
        fixture.engine.storedItems = [other]
        #expect(await store.websiteIcon(for: version) == nil)
        #expect(fixture.server.requests.count == 1)
    }

    @Test
    @MainActor
    func aQueuedItemReplacementCannotStartARequestForTheSameHost() async throws {
        let items = (0..<6).map { login("\($0)", "https://site\($0).example") }
        let fixture = IconFixture(items)
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.signIn()
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let versions = items.map { store.itemVersion(matching: $0) }
        let work = versions.map { version in Task { await store.websiteIcon(for: version) } }
        _ = try await eventually { gate.waitingCount == 4 ? true : nil }
        var replacements = items
        for index in replacements.indices {
            replacements[index].name = "Replacement"
        }
        fixture.engine.serverItems = replacements
        #expect(try await store.refreshIfChanged())
        fixture.engine.serverItems = items
        #expect(try await store.refreshIfChanged())
        gate.open()
        for task in work {
            #expect(await task.value == nil)
        }
        #expect(fixture.server.requests.count == 4)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
    }

    @Test
    @MainActor
    func revocationWinsAfterTheDiskWriteButBeforePublication() async throws {
        enum Change: CaseIterable {
            case disable, signOut, replace
        }
        for change in Change.allCases {
            var item = login("one", "https://site.example")
            item.reprompt = 1
            let fixture = IconFixture([item])
            defer { fixture.shared.tearDown() }
            let store = fixture.store
            try await fixture.signIn()
            let version = try #require(store.itemVersion(matching: item))
            let directory = fixture.directory
            let gate = OneShotGate()
            defer { gate.open() }
            fixture.engine.beforeWebsiteIconCheck = {
                if FileManager.default.fileExists(atPath: directory.path) {
                    gate.pass()
                }
            }
            let work = Task { await store.websiteIcon(for: version) }
            try await gate.waitUntilEntered()
            let staged = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            #expect(staged.count == 1)
            #expect(staged.allSatisfy { $0.hasPrefix(".") })
            switch change {
            case .disable:
                store.showWebsiteIcons = false
                store.showWebsiteIcons = true
            case .signOut:
                try await store.signOut()
            case .replace:
                let approval = try #require(store.repromptVersion(for: item.id))
                fixture.engine.storedItems[0].favorite.toggle()
                try store.reloadItemsFromSharedStorage()
                #expect(store.repromptVersion(for: item.id) == approval)
                #expect(store.itemVersion(for: item.id) != version)
            }
            gate.open()
            #expect(await work.value == nil)
            if FileManager.default.fileExists(atPath: directory.path) {
                let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                #expect(remaining.isEmpty)
            }
            #expect(fixture.server.requests.count == 1)
        }
    }

    @Test
    @MainActor
    func reusingAnEngineCannotSendItsLoginHostsToReplacementMetadata() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.signIn()
        let original = try #require(fixture.engine.websiteIconAccount)
        try await store.bootstrap()
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) != nil)
        let replacement = KeychainAccountMetadata(
            baseUrl: "https://other.example", email: original.email, deviceId: original.deviceId
        )
        try store.keychainStore.saveAccountMetadata(replacement)
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) == nil)
        for _ in 0..<2 {
            try await store.bootstrap()
            #expect(store.status == .unlocked)
            #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) == nil)
        }
        #expect(fixture.server.requests.count == 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        try store.keychainStore.saveAccountMetadata(original)
        try await store.bootstrap()
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) != nil)
        #expect(fixture.server.requests.count == 2)
    }

    @Test
    @MainActor
    func anUnboundEngineOrReplacedKeychainIdentityCannotAuthorizeQueuedLoads() async throws {
        let items = (0..<6).map { login("\($0)", "https://site\($0).example") }
        let fixture = IconFixture(items)
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        try await fixture.shared.signIn(store)
        #expect(await store.websiteIcon(for: store.itemVersion(matching: items[0])) == nil)
        #expect(fixture.server.requests.isEmpty)
        let metadata = try store.keychainStore.loadAccountMetadata()
        let original = try #require(metadata)
        fixture.engine.websiteIconAccount = original
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let versions = items.map { store.itemVersion(matching: $0) }
        let work = versions.map { version in Task { await store.websiteIcon(for: version) } }
        _ = try await eventually { gate.waitingCount == 4 ? true : nil }
        let changed = KeychainAccountMetadata(
            baseUrl: original.baseUrl, email: original.email, deviceId: "replacement"
        )
        try store.keychainStore.saveAccountMetadata(changed)
        gate.open()
        for task in work {
            #expect(await task.value == nil)
        }
        #expect(fixture.server.requests.count == 4)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        try await store.bootstrap()
        #expect(await store.websiteIcon(for: store.itemVersion(matching: items[0])) == nil)
        #expect(fixture.server.requests.count == 4)
    }

    @Test
    @MainActor
    func anUndeliveredOffAndOnCycleStillRevokesOutstandingLookups() async throws {
        let item = login("one", "https://site.example")
        let notifier = InProcessCrossProcessNotifier()
        let fixture = IconFixture([item], notifier: notifier)
        defer { fixture.shared.tearDown() }
        let peer = fixture.shared.makeStore(notifier: notifier)
        try await fixture.signIn()
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let version = try #require(fixture.store.itemVersion(matching: item))
        let work = Task { await fixture.store.websiteIcon(for: version) }
        _ = try await eventually { gate.waitingCount == 1 ? true : nil }
        notifier.holdDeliveries()
        peer.showWebsiteIcons = false
        peer.showWebsiteIcons = true
        gate.open()
        #expect(await work.value == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await fixture.store.websiteIcon(for: fixture.store.itemVersion(matching: item)) == nil)
        notifier.releaseHeldDeliveries()
        #expect(await fixture.store.websiteIcon(for: fixture.store.itemVersion(matching: item)) != nil)
        #expect(fixture.server.requests.count == 2)
    }

    @Test
    @MainActor
    func aSurvivingCacheFileCannotBeReadAfterAReenabledPreference() async throws {
        let item = login("one", "https://login.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        try await fixture.signIn()
        #expect(await fixture.store.websiteIcon(for: fixture.store.itemVersion(matching: item)) != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        let old = fixture.directory.appendingPathComponent(try #require(files.first))
        let previous = try Data(contentsOf: old)
        fixture.store.showWebsiteIcons = false
        fixture.store.showWebsiteIcons = true
        try FileManager.default.createDirectory(at: fixture.directory, withIntermediateDirectories: true)
        try previous.write(to: old)
        fixture.server.data = nil
        fixture.restartLoader()
        #expect(await fixture.store.websiteIcon(for: fixture.store.itemVersion(matching: item)) == nil)
        #expect(fixture.server.requests.count == 2)
    }

    @Test
    @MainActor
    func cachedImagesAreClearedByDisablingAndSigningOut() async throws {
        let item = login("one", "https://login.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        let store = fixture.store
        #expect(store.showWebsiteIcons)
        #expect(await store.websiteIcon(for: store.itemVersion(matching: item)) == nil)
        try await fixture.signIn()
        let version = try #require(store.itemVersion(matching: item))
        #expect(await store.websiteIcon(for: version) != nil)
        #expect(await store.websiteIcon(for: version) != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(files.count == 1)
        #expect(files.allSatisfy { $0.count == 64 && $0.allSatisfy(\.isHexDigit) })
        fixture.restartLoader()
        #expect(await store.websiteIcon(for: version) != nil)
        #expect(fixture.server.requests.count == 1)

        store.showWebsiteIcons = false
        #expect(!fixture.shared.makeStore().showWebsiteIcons)
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: version) == nil)
        #expect(fixture.server.requests.count == 1)
        store.showWebsiteIcons = true
        #expect(await store.websiteIcon(for: version) != nil)
        #expect(fixture.server.requests.count == 2)
        try await store.signOut()
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.path))
        #expect(await store.websiteIcon(for: version) == nil)
    }

    @Test
    @MainActor
    func missingInvalidAndFallbackIconsStayNegativeForOneDayAcrossRestarts() async throws {
        let item = login("one", "https://site.example")
        let fixture = IconFixture([item])
        defer { fixture.shared.tearDown() }
        try await fixture.signIn()
        let version = try #require(fixture.store.itemVersion(matching: item))
        let syntheticFallback = SHA256.hash(data: iconPNG).map { String(format: "%02x", $0) }.joined()
        for response in [nil, Data("invalid".utf8), iconPNG] {
            fixture.restartLoader(fallback: syntheticFallback)
            fixture.server.data = response
            let initial = fixture.server.requests.count
            #expect(await fixture.store.websiteIcon(for: version) == nil)
            #expect(await fixture.store.websiteIcon(for: version) == nil)
            fixture.clock.advance(by: .seconds(86_399))
            fixture.restartLoader(fallback: syntheticFallback)
            #expect(await fixture.store.websiteIcon(for: version) == nil)
            #expect(fixture.server.requests.count == initial + 1)
            fixture.clock.advance(by: .seconds(1))
        }
        fixture.server.data = iconPNG
        fixture.restartLoader()
        #expect(await fixture.store.websiteIcon(for: version) != nil)
        #expect(fixture.server.requests.count == 4)
    }

    @Test
    @MainActor
    func concurrentLoadsShareARequestAndRespectTheActiveLimit() async throws {
        let items = (0..<9).map { login("\($0)", "https://site\($0).example") }
        let alias = login("alias", "https://site0.example/other")
        let fixture = IconFixture(items + [alias])
        defer { fixture.shared.tearDown() }
        try await fixture.signIn()
        let gate = AsyncGate()
        fixture.server.gate = gate
        defer { gate.open() }
        let versions = items.map { fixture.store.itemVersion(matching: $0) }
        let aliasVersion = try #require(fixture.store.itemVersion(matching: alias))
        let work = (versions + versions + [aliasVersion]).map { version in
            Task { await fixture.store.websiteIcon(for: version) }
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
            case disable, signOut, lock, switchAccount, bootstrap, sharedPreference
        }
        for change in Change.allCases {
            let items = (0..<6).map { login("\($0)", "https://site\($0).example") }
            let notifier = InProcessCrossProcessNotifier()
            let fixture = IconFixture(items, notifier: notifier)
            defer { fixture.shared.tearDown() }
            let store = fixture.store
            try await fixture.signIn()
            let gate = AsyncGate()
            fixture.server.gate = gate
            defer { gate.open() }
            let versions = items.map { store.itemVersion(matching: $0) }
            let work = versions.map { version in Task { await store.websiteIcon(for: version) } }
            _ = try await eventually { gate.waitingCount >= 4 ? true : nil }
            switch change {
            case .disable:
                store.showWebsiteIcons = false
                store.showWebsiteIcons = true
            case .signOut:
                try await store.signOut()
                fixture.engine.storedItems = items
                try await fixture.signIn()
            case .lock:
                try await store.lock()
                try await store.unlockWithPassword(fixture.engine.expectedMasterPassword)
            case .bootstrap:
                try await store.bootstrap()
                try await store.bootstrap()
            case .switchAccount:
                _ = try await store.signIn(
                    baseUrl: "https://other-vault.example",
                    email: "bob@example.com",
                    masterPassword: fixture.engine.expectedMasterPassword
                )
                let metadata = try store.keychainStore.loadAccountMetadata()
                fixture.engine.websiteIconAccount = try #require(metadata)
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
            if change != .disable && change != .sharedPreference {
                #expect(await store.websiteIcon(for: versions[0]) == nil)
            }
            #expect(await store.websiteIcon(for: store.itemVersion(matching: items[0])) != nil)
            #expect(fixture.server.requests.count == 5)
        }
    }

    @Test
    @MainActor
    func sharedActiveIconSurvivesOneLoginChangingOrCancelling() async throws {
        enum Change: CaseIterable {
            case editFirst, removeFirst, cancelFirst, editLater, cancelLater
        }
        for change in Change.allCases {
            let first = login("first", "https://site.example")
            let later = login("later", "https://site.example/other")
            let fixture = IconFixture([first, later])
            defer { fixture.shared.tearDown() }
            try await fixture.signIn()
            let gate = AsyncGate()
            fixture.server.gate = gate
            defer { gate.open() }
            let original = try await fixture.begin(first)
            _ = try await eventually { gate.waitingCount == 1 ? true : nil }
            let joined = try await fixture.begin(later)
            switch change {
            case .editFirst:
                var replacement = first
                replacement.favorite.toggle()
                try fixture.replaceItems([replacement, later])
            case .removeFirst:
                try fixture.replaceItems([later])
            case .cancelFirst:
                original.cancel()
            case .editLater:
                var replacement = later
                replacement.favorite.toggle()
                try fixture.replaceItems([first, replacement])
            case .cancelLater:
                joined.cancel()
            }
            gate.open()
            let keepFirst = change == .editLater || change == .cancelLater
            let firstReceived = await original.value != nil
            let laterReceived = await joined.value != nil
            #expect(firstReceived == keepFirst)
            #expect(laterReceived != keepFirst)
            #expect(fixture.server.requests.count == 1)
            #expect(try fixture.cachedFileCount() == 1)

            let store = fixture.store
            let survivor = store.itemVersion(matching: keepFirst ? first : later)
            fixture.server.data = nil
            fixture.restartLoader()
            #expect(await store.websiteIcon(for: survivor) != nil)
            try FileManager.default.removeItem(at: fixture.directory)
            #expect(await store.websiteIcon(for: survivor) != nil)
            #expect(fixture.server.requests.count == 1)
        }
    }

    @Test
    @MainActor
    func queuedSharedIconsUseOnlyLiveWaitersAndReleaseTheirSlots() async throws {
        enum Change: CaseIterable {
            case removeFirst, cancelFirst, removeBoth, cancelBoth
        }
        for change in Change.allCases {
            let busy = (0..<4).map { login("\($0)", "https://busy\($0).example") }
            let first = login("first", "https://site.example")
            let later = login("later", "https://site.example/other")
            let fixture = IconFixture(busy + [first, later])
            defer { fixture.shared.tearDown() }
            try await fixture.signIn()
            let gate = AsyncGate()
            fixture.server.gate = gate
            defer { gate.open() }
            var blockers: [Task<CGImage?, Never>] = []
            for item in busy {
                blockers.append(try await fixture.begin(item))
            }
            _ = try await eventually { gate.waitingCount == 4 ? true : nil }
            let original = try await fixture.begin(first)
            let joined = try await fixture.begin(later)
            #expect(fixture.store.websiteIcons.active == 4)
            #expect(fixture.server.requests.count == 4)
            switch change {
            case .removeFirst:
                try fixture.replaceItems(busy + [later])
            case .cancelFirst:
                original.cancel()
            case .removeBoth:
                try fixture.replaceItems(busy)
            case .cancelBoth:
                original.cancel()
                joined.cancel()
            }
            gate.open()
            for blocker in blockers {
                #expect(await blocker.value != nil)
            }
            let survives = change == .removeFirst || change == .cancelFirst
            #expect(await original.value == nil)
            let received = await joined.value != nil
            #expect(received == survives)
            let expected = survives ? 5 : 4
            #expect(fixture.server.requests.count == expected)
            #expect(try fixture.cachedFileCount() == expected)
            _ = try await eventually { fixture.store.websiteIcons.active == 0 ? true : nil }
        }
    }

    @Test
    @MainActor
    func sharedIconRevalidatesAtPublicationAfterEitherLoginChanges() async throws {
        enum Change: CaseIterable {
            case removeFirst, removeLater, removeBoth
        }
        for change in Change.allCases {
            let first = login("first", "https://site.example")
            let later = login("later", "https://site.example/other")
            let fixture = IconFixture([first, later])
            defer { fixture.shared.tearDown() }
            try await fixture.signIn()
            let fetch = AsyncGate()
            let publication = OneShotGate(holdsFirstPassOnly: true)
            fixture.server.gate = fetch
            defer {
                fetch.open()
                publication.open()
            }
            let directory = fixture.directory
            fixture.engine.beforeWebsiteIconCheck = {
                if FileManager.default.fileExists(atPath: directory.path) {
                    publication.pass()
                }
            }
            let original = try await fixture.begin(first)
            _ = try await eventually { fetch.waitingCount == 1 ? true : nil }
            let joined = try await fixture.begin(later)
            fetch.open()
            try await publication.waitUntilEntered()
            #expect(try fixture.cachedFileCount() == 1)
            switch change {
            case .removeFirst:
                try fixture.replaceItems([later])
            case .removeLater:
                try fixture.replaceItems([first])
            case .removeBoth:
                try fixture.replaceItems([])
            }
            publication.open()
            let firstReceived = await original.value != nil
            let laterReceived = await joined.value != nil
            #expect(firstReceived == (change == .removeLater))
            #expect(laterReceived == (change == .removeFirst))
            #expect(fixture.server.requests.count == 1)
            if change == .removeBoth {
                #expect(try fixture.cachedFileCount() == 0)
                try fixture.replaceItems([first, later])
                fixture.server.data = nil
                let version = fixture.store.itemVersion(matching: first)
                #expect(await fixture.store.websiteIcon(for: version) == nil)
                #expect(fixture.server.requests.count == 2)
            } else {
                #expect(publication.enteredCount == 2)
                #expect(try fixture.cachedFileCount() == 1)
            }
        }
    }

    @Test
    @MainActor
    func aLaterLoginCannotAdoptAnAlreadyRevokedIconTransfer() async throws {
        let first = login("first", "https://site.example")
        let later = login("later", "https://site.example/other")
        let fixture = IconFixture([first, later])
        defer { fixture.shared.tearDown() }
        try await fixture.signIn()
        let stale = AsyncGate()
        let fresh = AsyncGate()
        fixture.server.gate = stale
        defer {
            stale.open()
            fresh.open()
        }
        let original = try await fixture.begin(first)
        _ = try await eventually { stale.waitingCount == 1 ? true : nil }
        try fixture.replaceItems([later])
        fixture.server.gate = fresh
        let replacement = try await fixture.begin(later)
        _ = try await eventually { fresh.waitingCount == 1 ? true : nil }
        stale.open()
        _ = try await eventually { fixture.store.websiteIcons.active == 1 ? true : nil }
        #expect(await original.value == nil)
        #expect(try fixture.cachedFileCount() == 0)
        fixture.server.data = nil
        fresh.open()
        #expect(await replacement.value == nil)
        #expect(fixture.server.requests.count == 2)
        #expect(try fixture.cachedFileCount() == 1)
    }

    @Test
    @MainActor
    func cancelledSharedIconCannotPublishOrRemoveItsSameVersionReplacement() async throws {
        let first = login("first", "https://site.example")
        let later = login("later", "https://site.example/other")
        let fixture = IconFixture([first, later])
        defer { fixture.shared.tearDown() }
        try await fixture.signIn()
        let stale = AsyncGate()
        let fresh = AsyncGate()
        fixture.server.gate = stale
        defer {
            stale.open()
            fresh.open()
        }
        let original = try await fixture.begin(first)
        _ = try await eventually { stale.waitingCount == 1 ? true : nil }
        let joined = try await fixture.begin(later)
        original.cancel()
        joined.cancel()
        let loader = fixture.store.websiteIcons
        let version = try #require(fixture.store.itemVersion(matching: first))
        _ = try await eventually { loader.hasWaiter(for: version) ? nil : true }
        #expect(await original.value == nil)
        #expect(await joined.value == nil)
        fixture.server.gate = fresh
        let replacement = try await fixture.begin(first)
        _ = try await eventually { fresh.waitingCount == 1 ? true : nil }
        stale.open()
        _ = try await eventually { loader.active == 1 ? true : nil }
        #expect(try fixture.cachedFileCount() == 0)
        #expect(loader.hasWaiter(for: version))
        let other = try await fixture.begin(later)
        fresh.open()
        #expect(await replacement.value != nil)
        #expect(await other.value != nil)
        #expect(fixture.server.requests.count == 2)
        #expect(try fixture.cachedFileCount() == 1)
        #expect(loader.active == 0)
    }

    @Test
    @MainActor
    func sharedIconMissesAndRejectedImagesDoNotRetry() async throws {
        for response in [nil, Data("invalid".utf8)] {
            let first = login("first", "https://site.example")
            let later = login("later", "https://site.example/other")
            let fixture = IconFixture([first, later])
            defer { fixture.shared.tearDown() }
            try await fixture.signIn()
            let gate = AsyncGate()
            fixture.server.gate = gate
            fixture.server.data = response
            defer { gate.open() }
            let original = try await fixture.begin(first)
            _ = try await eventually { gate.waitingCount == 1 ? true : nil }
            let joined = try await fixture.begin(later)
            try fixture.replaceItems([later])
            gate.open()
            #expect(await original.value == nil)
            #expect(await joined.value == nil)
            #expect(fixture.server.requests.count == 1)
            #expect(try fixture.cachedFileCount() == 1)
            fixture.server.data = iconPNG
            let version = fixture.store.itemVersion(matching: later)
            #expect(await fixture.store.websiteIcon(for: version) == nil)
            fixture.restartLoader()
            #expect(await fixture.store.websiteIcon(for: version) == nil)
            #expect(fixture.server.requests.count == 1)
            fixture.clock.advance(by: .seconds(86_400))
            #expect(await fixture.store.websiteIcon(for: version) != nil)
            #expect(fixture.server.requests.count == 2)
        }
    }

    @Test
    @MainActor
    func sessionAndPreferenceChangesRevokeActiveAndQueuedSharedIcons() async throws {
        enum Change: CaseIterable {
            case disable, lock, account
        }
        for change in Change.allCases {
            let busy = (0..<3).map { login("\($0)", "https://busy\($0).example") }
            let first = login("first", "https://site.example")
            let later = login("later", "https://site.example/other")
            let queued = login("queued", "https://queued.example")
            let alias = login("alias", "https://queued.example/other")
            let fixture = IconFixture(busy + [first, later, queued, alias])
            defer { fixture.shared.tearDown() }
            try await fixture.signIn()
            let store = fixture.store
            let gate = AsyncGate()
            fixture.server.gate = gate
            defer { gate.open() }
            var work: [Task<CGImage?, Never>] = []
            for item in busy + [first] {
                work.append(try await fixture.begin(item))
            }
            _ = try await eventually { gate.waitingCount == 4 ? true : nil }
            for item in [later, queued, alias] {
                work.append(try await fixture.begin(item))
            }
            let original = try #require(fixture.engine.websiteIconAccount)
            switch change {
            case .disable:
                store.showWebsiteIcons = false
                store.showWebsiteIcons = true
            case .lock:
                try await store.lock()
                try await store.unlockWithPassword(fixture.engine.expectedMasterPassword)
            case .account:
                let changed = KeychainAccountMetadata(
                    baseUrl: original.baseUrl, email: original.email, deviceId: "replacement"
                )
                try store.keychainStore.saveAccountMetadata(changed)
            }
            gate.open()
            for task in work {
                #expect(await task.value == nil)
            }
            _ = try await eventually { store.websiteIcons.active == 0 ? true : nil }
            #expect(fixture.server.requests.count == 4)
            #expect(try fixture.cachedFileCount() == 0)
            if change == .account {
                try store.keychainStore.saveAccountMetadata(original)
            }
            #expect(await store.websiteIcon(for: store.itemVersion(matching: later)) != nil)
            #expect(fixture.server.requests.count == 5)
        }
    }
}
