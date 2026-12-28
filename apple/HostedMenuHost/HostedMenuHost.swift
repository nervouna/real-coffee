import AppKit
import Observation
import RealCoffeeKit
import SwiftUI

@main
@MainActor
final class HostedMenuHost: NSObject, NSApplicationDelegate {
    private var window: DeliveryWindow?

    static func main() {
        let app = NSApplication.shared
        let host = HostedMenuHost()
        app.setActivationPolicy(.regular)
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let executable = Bundle.main.executableURL,
              executable.lastPathComponent == "HostedMenuHost",
              let run = MenuRun(environment: ProcessInfo.processInfo.environment, executable: executable)
        else {
            exit(EXIT_FAILURE)
        }
        Task {
            do {
                try run.report("RC_MENU host environment-accepted")
                try await present(run)
            } catch {
                NSApp.terminate(nil)
            }
        }
    }

    private func present(_ run: MenuRun) async throws {
        let engine = TestVaultEngine()
        let fixture = TestFixtures.login(id: "probe", name: "Fixture", username: "probe", password: MenuRun.password)
        engine.storedItems = [fixture]
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.dev.menu",
            storagePaths: StoragePaths(baseDirectory: run.root.appending(path: "store"), source: .custom)
        )
        let store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(environment: environment, backend: TestKeychainBackend()),
            biometricAuthenticator: TestBiometricAuthenticator(available: false),
            clipboardService: ClipboardService(pasteboard: NSPasteboard(name: .init(rawValue: run.pasteboardName))),
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: RecordingCredentialIdentityStore())
        )
        try run.report("RC_MENU fixture signing-in")
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid",
            email: "probe@example.invalid",
            masterPassword: UUID().uuidString
        )
        guard store.status == .unlocked, store.items.count == 1,
              let item = store.items.first, item.id == fixture.id,
              item.login?.username == "probe", item.login?.password == MenuRun.password
        else {
            try run.report("RC_MENU fixture mismatch")
            NSApp.terminate(nil)
            return
        }
        try run.report("RC_MENU fixture ready")
        let model = VaultSplitViewModel()
        model.selectedItemId = item.id
        let detail = ItemDetailView(store: store, splitViewModel: model, item: item)
        let window = DeliveryWindow(run: run)
        self.window = window
        window.observePasswordPresentation(model: model, store: store)
        window.contentView = NSHostingView(rootView: detail)
        window.center()
        try run.report("RC_MENU window created")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try run.report("RC_MENU window presented")
    }

    func applicationWillTerminate(_ notification: Notification) {
        window?.finish()
    }
}

private final class DeliveryWindow: NSWindow {
    private struct MenuItemSample: Equatable {
        let identity: ObjectIdentifier
        let frame: NSRect
        let enabled: Bool
    }

    private let run: MenuRun
    private var receipt = MenuReceipt()
    private var lostFocus = false
    private var trackedMenu: NSMenu?
    private var previousIdentifier: String?
    private var menuTimer: Timer?
    private var previousSample: [MenuItemSample] = []

    init(run: MenuRun) {
        self.run = run
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        title = run.title
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuStarted), name: NSMenu.didBeginTrackingNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(menuEnded), name: NSMenu.didEndTrackingNotification, object: nil
        )
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func observePasswordPresentation(model: VaultSplitViewModel, store: VaultStore) {
        withObservationTracking {
            _ = model.largeTypePresentationId
        } onChange: { [weak self, weak model, weak store] in
            let changedAt = DispatchTime.now().uptimeNanoseconds
            Task { @MainActor [weak self, weak model, weak store] in
                guard let self, let model, let store, self.receipt.focused, self.isKeyWindow, NSApp.isActive,
                      self.trackedMenu == nil, self.receipt.primaryAt > 0, self.receipt.primaryAt <= changedAt,
                      model.selectedItemId == "probe", let presented = model.presentedLargeType(store: store),
                      presented.label == "Password", presented.value == MenuRun.password
                else { return }
                self.receipt.passwordPresentedAt = changedAt
                self.run.record(self.receipt)
            }
        }
    }

    func finish() {
        NotificationCenter.default.removeObserver(self)
        stopSampling()
        trackedMenu?.cancelTracking()
        close()
    }

    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren()
        guard receipt.menuInWindow, receipt.menuPopulated, let menu = trackedMenu,
              receipt.focused, isKeyWindow, NSApp.isActive, receipt.trackingClick == receipt.count,
              menu.accessibilityIdentifier() == run.menuIdentifier(for: receipt.count),
              children?.contains(where: { ($0 as? NSMenu) === menu }) != true else {
            return children
        }
        return (children ?? []) + [menu]
    }

    override func becomeKey() {
        super.becomeKey()
        receipt.focused = !lostFocus
        run.record(receipt)
    }

    override func resignKey() {
        lostFocus = true
        receipt.focused = false
        run.record(receipt)
        super.resignKey()
    }

    @objc private func menuStarted(_ notification: Notification) {
        guard trackedMenu == nil, let menu = notification.object as? NSMenu, menu !== NSApp.mainMenu,
              NSApp.isActive, isKeyWindow, receipt.focused, receipt.count > receipt.trackingClick else {
            try? run.report("RC_MENU host invalid-tracking")
            NSApp.terminate(nil)
            return
        }
        trackedMenu = menu
        previousIdentifier = menu.accessibilityIdentifier()
        let identifier = run.menuIdentifier(for: receipt.count)
        menu.setAccessibilityIdentifier(identifier)
        guard menu.accessibilityIdentifier() == identifier else {
            try? run.report("RC_MENU host popup-identity-mismatch")
            NSApp.terminate(nil)
            return
        }
        receipt.menuStarts += 1
        receipt.trackingClick = receipt.count
        run.record(receipt)
        let timer = Timer(
            timeInterval: 0.05, target: self, selector: #selector(sampleMenu(_:)), userInfo: nil, repeats: true
        )
        menuTimer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func sampleMenu(_ timer: Timer) {
        guard timer === menuTimer, let menu = trackedMenu, receipt.trackingClick == receipt.count,
              NSApp.isActive, isKeyWindow, receipt.focused else {
            try? run.report("RC_MENU host invalid-tracking")
            NSApp.terminate(nil)
            return
        }
        guard menu.accessibilityIdentifier() == run.menuIdentifier(for: receipt.count) else {
            try? run.report("RC_MENU host appkit-identifier-lost")
            NSApp.terminate(nil)
            return
        }
        let visible = menu.items.filter { $0.menu === menu && !$0.isSeparatorItem && !$0.isHidden }
        let populated = !visible.isEmpty
        let sample = visible.map { item in
            MenuItemSample(identity: ObjectIdentifier(item), frame: item.accessibilityFrame(), enabled: item.isEnabled)
        }
        if receipt.menuSampledAt == 0 {
            try? run.report("RC_MENU host appkit-identifier-retained")
        }
        if receipt.menuSampledAt == 0 || populated != receipt.menuPopulated {
            try? run.report(populated ? "RC_MENU host appkit-populated" : "RC_MENU host appkit-empty")
        }
        receipt.menuSampledAt = DispatchTime.now().uptimeNanoseconds
        if !populated || sample != previousSample {
            receipt.menuStableSince = receipt.menuSampledAt
        }
        previousSample = sample
        receipt.menuPopulated = populated
        let request = run.exposureRequest(for: receipt.count)
        if populated, !receipt.menuInWindow, FileManager.default.fileExists(atPath: request.path) {
            receipt.menuInWindow = true
            receipt.menuStableSince = receipt.menuSampledAt
            NSAccessibility.post(element: self, notification: .layoutChanged, userInfo: [.uiElements: [menu]])
            try? run.report("RC_MENU host appkit-window-exposure")
        }
        run.record(receipt)
    }

    private func stopSampling() {
        menuTimer?.invalidate()
        menuTimer = nil
        previousSample = []
        receipt.menuSampledAt = 0
        receipt.menuStableSince = 0
        receipt.menuPopulated = false
        receipt.menuInWindow = false
        trackedMenu?.setAccessibilityIdentifier(previousIdentifier)
        previousIdentifier = nil
    }

    @objc private func menuEnded(_ notification: Notification) {
        let endedAt = DispatchTime.now().uptimeNanoseconds
        guard let menu = notification.object as? NSMenu, menu === trackedMenu,
              receipt.trackingClick == receipt.count, NSApp.isActive, isKeyWindow, receipt.focused else {
            try? run.report("RC_MENU host invalid-tracking")
            NSApp.terminate(nil)
            return
        }
        stopSampling()
        trackedMenu = nil
        receipt.menuEnds += 1
        receipt.endedAt = endedAt
        run.record(receipt)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || event.type == .leftMouseDown {
            guard event.window === self, NSApp.isActive, isKeyWindow, receipt.focused, trackedMenu == nil else {
                try? run.report("RC_MENU host refused-click")
                NSApp.terminate(nil)
                return
            }
        }
        if event.type == .rightMouseUp || event.type == .leftMouseUp {
            receipt.released = receipt.count
            run.record(receipt)
        }
        let controlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        if event.type == .leftMouseDown && !controlClick {
            receipt.primaryCount += 1
            receipt.primaryAt = DispatchTime.now().uptimeNanoseconds
            receipt.primaryPoint = CGPoint(x: event.locationInWindow.x, y: frame.height - event.locationInWindow.y)
            run.record(receipt)
        }
        guard event.type == .rightMouseDown || controlClick else {
            super.sendEvent(event)
            return
        }
        receipt.count += 1
        receipt.receivedAt = DispatchTime.now().uptimeNanoseconds
        receipt.point = CGPoint(x: event.locationInWindow.x, y: frame.height - event.locationInWindow.y)
        receipt.kind = controlClick ? "control-click" : "right-click"
        run.record(receipt)
        super.sendEvent(event)
        receipt.completed = receipt.count
        run.record(receipt)
    }
}
