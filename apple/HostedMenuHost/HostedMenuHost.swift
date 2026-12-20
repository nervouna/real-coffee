import AppKit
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
        window.contentView = NSHostingView(rootView: detail)
        window.center()
        try run.report("RC_MENU window created")
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        try run.report("RC_MENU window presented")
    }

    func applicationWillTerminate(_ notification: Notification) {
        window?.close()
    }
}

private final class DeliveryWindow: NSWindow {
    private let run: MenuRun
    private var receipt = MenuReceipt()
    private var lostFocus = false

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
    }

    required init?(coder: NSCoder) {
        return nil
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
        receipt.menuStarts += 1
        run.record(receipt)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseUp || event.type == .leftMouseUp {
            receipt.released = receipt.count
            run.record(receipt)
        }
        let controlClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard event.type == .rightMouseDown || controlClick else {
            super.sendEvent(event)
            return
        }
        guard event.window === self, NSApp.isActive, isKeyWindow, receipt.focused else {
            exit(EXIT_FAILURE)
        }
        receipt.count += 1
        receipt.point = CGPoint(x: event.locationInWindow.x, y: frame.height - event.locationInWindow.y)
        receipt.kind = controlClick ? "control-click" : "right-click"
        run.record(receipt)
        super.sendEvent(event)
        receipt.completed = receipt.count
        run.record(receipt)
    }
}
