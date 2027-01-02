import AuthenticationServices
import RealCoffeeKit
import SwiftUI
import XCTest
@testable import RealCoffeeiOS

private actor SettingsIdentities: CredentialIdentityStoreClient {
    private var enabled = false
    private var heldStatus: AsyncStream<Void>?
    private(set) var calls = 0
    private let gate: AsyncStream<Void>

    init(gate: AsyncStream<Void>) {
        self.gate = gate
    }

    func enable() { enabled = true }

    func holdStatus(until release: AsyncStream<Void>) {
        heldStatus = release
    }

    func state() async -> CredentialIdentityStoreState {
        let status = CredentialIdentityStoreState(isEnabled: enabled, supportsIncrementalUpdates: false)
        if let gate = heldStatus {
            heldStatus = nil
            for await _ in gate { break }
        }
        return status
    }

    func replaceCredentialIdentities(_ identities: sending [any ASCredentialIdentity]) async throws {
        calls += 1
        if calls == 1 {
            for await _ in gate { break }
            throw FfiError.InvalidInput(message: "Synthetic identity failure")
        }
    }

    func removeAllCredentialIdentities() async throws {}
}

final class iOSSettingsSyncTests: XCTestCase {
    @MainActor
    func testVaultAndIdentitySyncKeepBusyFailuresAndRetriesSeparate() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let identities = SettingsIdentities(gate: gate)
        let harness = iOSTestStoreHarness.make(identityStore: identities)
        defer { harness.cleanup() }
        let store = harness.store
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "a@example.invalid", masterPassword: UUID().uuidString
        )
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: { await identities.state().isEnabled },
            requestTurnOn: nil, openCredentialSettings: {}
        )
        await helper.refreshStatus()
        let sync = iOSSettingsSync()
        XCTAssertFalse(sync.canSyncAutoFill(store: store, helper: helper))
        await sync.syncAutoFill(store: store, helper: helper)
        XCTAssertEqual(sync.autoFill, .idle)

        let (signal, entered) = AsyncStream<Bool>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        harness.engine.holdNextSnapshot {
            entered.yield(true)
            guard resume.wait(timeout: .now() + 20) == .success else { throw POSIXError(.ETIMEDOUT) }
            throw FfiError.InvalidInput(message: "Synthetic vault failure")
        }
        let pending = Task {
            defer { entered.finish() }
            await sync.syncVault(store: store)
        }
        var iterator = signal.makeAsyncIterator()
        let held = await iterator.next()
        XCTAssertEqual(held, true)
        XCTAssertEqual(sync.vault, .syncing)
        XCTAssertTrue(store.syncInProgress)
        XCTAssertFalse(sync.canSyncVault(store: store))
        XCTAssertEqual(sync.autoFill, .idle)
        resume.signal()
        await pending.value
        XCTAssertEqual(sync.vault, .failed("Synthetic vault failure"))
        XCTAssertFalse(store.syncInProgress)
        XCTAssertTrue(sync.canSyncVault(store: store))
        await sync.syncVault(store: store)
        XCTAssertEqual(sync.vault, .complete)
        XCTAssertNotNil(store.lastSyncAt)
        XCTAssertEqual(harness.engine.syncCallCount, 2)
        let disabledCalls = await identities.calls
        XCTAssertEqual(disabledCalls, 0)

        await identities.enable()
        await helper.refreshStatus()
        XCTAssertTrue(sync.canSyncAutoFill(store: store, helper: helper))
        let write = Task { await sync.syncAutoFill(store: store, helper: helper) }
        let deadline = ContinuousClock.now + .seconds(5)
        while await identities.calls == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        let started = await identities.calls
        XCTAssertEqual(started, 1)
        XCTAssertEqual(sync.autoFill, .syncing)
        XCTAssertFalse(sync.canSyncAutoFill(store: store, helper: helper))
        XCTAssertFalse(store.syncInProgress)
        release.yield(())
        await write.value
        XCTAssertEqual(sync.autoFill, .failed("Synthetic identity failure"))
        XCTAssertTrue(sync.canSyncAutoFill(store: store, helper: helper))
        await sync.syncAutoFill(store: store, helper: helper)
        XCTAssertEqual(sync.autoFill, .complete)
        let writes = await identities.calls
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(harness.engine.syncCallCount, 2)
        XCTAssertEqual(sync.vault, .complete)
    }
}

@MainActor
@Observable
private final class SettingsScene {
    var phase = ScenePhase.active
    var observed: ScenePhase?
}

private struct SettingsSceneHost: View {
    let scene: SettingsScene
    let settings: iOSSettingsView

    var body: some View {
        settings
            .environment(\.scenePhase, scene.phase)
            .onChange(of: scene.phase, initial: true) { _, phase in scene.observed = phase }
    }
}

extension iOSSettingsSyncTests {
    @MainActor
    func testReturningFromCredentialSettingsRefreshesAnOpenAutoFillPage() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        harness.engine.currentStatus = .unlocked
        try await harness.store.bootstrap()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let identity = SettingsIdentities(gate: gate)
        let helper = AutoFillSettingsHelper(
            fetchIsEnabled: { await identity.state().isEnabled },
            requestTurnOn: { false },
            openCredentialSettings: { await identity.enable() }
        )
        let settings = iOSSettingsView(
            store: harness.store,
            splitViewModel: VaultSplitViewModel(userDefaults: harness.userDefaults),
            lifecycleCoordinator: iOSAppLifecycleCoordinator(store: harness.store, userDefaults: harness.userDefaults),
            clipboardBanner: ClipboardBannerController(),
            autoFillHelper: helper,
            initialPage: .autoFill
        )
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try XCTUnwrap(windows.first))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let scene = SettingsScene()
        window.rootViewController = UIHostingController(rootView: SettingsSceneHost(scene: scene, settings: settings))
        window.isHidden = false
        try await waitUntil { scene.observed == .active && helper.hasCheckedStatus }
        XCTAssertFalse(helper.isEnabled)
        await identity.holdStatus(until: gate)
        let stale = Task { await helper.refreshStatus() }
        try await waitUntil { helper.isRefreshing }
        scene.phase = .inactive
        try await waitUntil { scene.observed == .inactive }
        await helper.openAutoFillSettings { _ in XCTFail("Unexpected fallback") }
        XCTAssertFalse(helper.isEnabled)
        scene.phase = .active
        try await waitUntil { scene.observed == .active && helper.isEnabled }
        release.finish()
        await stale.value
        XCTAssertTrue(helper.isEnabled)
        XCTAssertFalse(helper.isRefreshing)
        XCTAssertFalse(helper.canRequestTurnOn)
    }

    @MainActor
    private func waitUntil(
        file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Settings did not reflect the expected scene state", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }
}
