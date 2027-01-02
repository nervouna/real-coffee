import AppKit
import Darwin
import RealCoffeeKit
import SwiftUI

@main
struct CommandWalkthroughHost: App {
    @NSApplicationDelegateAdaptor(CommandFixture.self) private var fixture
    @Environment(\.openWindow) private var openWindow
    @State private var topic = HelpTopic.overview

    var body: some Scene {
        Window(Text(verbatim: fixture.run.title), id: "main") {
            Group {
                if fixture.store.status == .unlocked {
                    MainVaultView(store: fixture.store, splitViewModel: fixture.model)
                } else if fixture.store.status == .locked {
                    Text("Fixture locked")
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 780, minHeight: 520)
            .background(VaultWindowMarker(marker: fixture.anchor).allowsHitTesting(false))
            .task {
                fixture.quick.onOpenMainWindow = {
                    openWindow(id: "main")
                    NSApp.activate()
                }
                await fixture.prepare()
            }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            VaultCommands(
                quickAccessShortcut: "⌥Space",
                showQuickAccess: { fixture.quickController.show() },
                helpMenu: HelpMenu(topic: $topic) { openWindow(id: $0) }
            )
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })
    }
}

@MainActor
final class CommandFixture: NSObject, NSApplicationDelegate {
    let run: CommandRun
    let anchor = NSView(frame: .zero)
    let store: VaultStore
    let model: VaultSplitViewModel
    let quick = QuickAccessViewModel()
    let quickController: QuickAccessPanelController
    let large: LargeTypeWindowController
    let engine = TestVaultEngine()
    let trash = TrashMoveGate()
    let board: NSPasteboard
    let login = TestFixtures.login(
        id: "login", name: "Zephyr", username: "reader", password: String(UUID().uuidString.prefix(10))
    )
    let note = TestFixtures.secureNote(id: "note", name: "Apricot", notes: nil)
    private let caller: Int32
    private var prepared = false
    private var tracking = Set<ObjectIdentifier>()
    private var monitor: Any?
    private var lastRequest: UUID?
    private(set) var current: CommandStep?
    private var remaining = CommandStep.allCases[...]
    private(set) var selectedTextKeys = 0
    var boardGeneration: Int
    var saved: FfiVaultItem?
    private var sawNameClick = false
    var nameClick: (window: NSWindow, point: NSPoint)?
    weak var nameField: NSTextField?
    var promptID: UUID?
    weak var promptWindow: NSWindow?
    var panelID: UUID?

    override init() {
        let environment = ProcessInfo.processInfo.environment
        guard let executable = Bundle.main.executableURL, Bundle.main.bundleIdentifier == CommandRun.identifier,
              let session = CommandRun(environment, executable: executable, role: .host),
              let raw = environment["RC_COMMAND_CALLER"], let process = Int32(raw),
              session.acceptsCaller(process, role: .runner),
              let defaults = UserDefaults(suiteName: session.title) else { exit(EXIT_FAILURE) }
        alarm(260)
        run = session
        caller = process
        let pasteboard = NSPasteboard(name: .init(rawValue: session.title))
        board = pasteboard
        boardGeneration = pasteboard.changeCount
        let isolated = AppEnvironment(
            appGroupIdentifier: session.title,
            keychainService: CommandRun.identifier,
            storagePaths: StoragePaths(baseDirectory: session.root.appending(path: "vault"), source: .custom),
            deviceName: "Command fixture"
        )
        let backend = engine
        backend.storedItems = [login, note]
        trash.open()
        backend.trashMoveGate = trash
        store = VaultStore(
            environment: isolated,
            keychainStore: KeychainStore(environment: isolated, backend: TestKeychainBackend()),
            biometricAuthenticator: TestBiometricAuthenticator(available: false),
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            engine: backend,
            engineFactory: { _, _, _, _ in backend },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: RecordingCredentialIdentityStore())
        )
        model = VaultSplitViewModel(userDefaults: defaults)
        large = LargeTypeWindowController(store: store, viewModel: model)
        quickController = QuickAccessPanelController(
            store: store, viewModel: quick, mainModel: model, largeTypeController: large
        )
        super.init()
        do {
            try run.record("fixtureBound")
        } catch {
            exit(EXIT_FAILURE)
        }
        model.selectedSection = .secureNotes
        model.selectedItemId = note.id
        _ = VaultMenuTitle.shared
    }

    func prepare() async {
        guard !prepared else { return }
        prepared = true
        do {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: "test@example.invalid", masterPassword: UUID().uuidString
            )
        } catch {
            exit(EXIT_FAILURE)
        }
        guard store.status == .unlocked, run.acceptsCaller(caller, role: .runner), run.isArmed else {
            exit(EXIT_FAILURE)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(track(_:)), name: NSMenu.didBeginTrackingNotification, object: nil)
        center.addObserver(self, selector: #selector(track(_:)), name: NSMenu.didEndTrackingNotification, object: nil)
        center.addObserver(
            self, selector: #selector(editingEnded(_:)), name: NSControl.textDidEndEditingNotification, object: nil
        )
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown {
                guard self.current == .folderLogin else { return event }
                self.nameClick = nil
                guard !self.sawNameClick else { return event }
                self.sawNameClick = true
                if let sheet = self.anchor.window?.attachedSheet, sheet === event.window, sheet.isKeyWindow {
                    self.nameClick = (sheet, event.locationInWindow)
                }
                return event
            }
            if self.current == .selectAll, let main = self.anchor.window, main.isKeyWindow,
               event.window === main, self.editing(main, text: "z", selected: true),
               event.charactersIgnoringModifiers == "p", !event.isARepeat,
               event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command {
                self.selectedTextKeys += 1
            }
            return event
        }
        guard monitor != nil else { exit(EXIT_FAILURE) }
        let timer = Timer(timeInterval: 0.04, target: self, selector: #selector(sample(_:)), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .modalPanel)
        NSApp.activate()
    }

    @objc private func editingEnded(_ notification: Notification) {
        if let field = notification.object as? NSTextField, nameField === field { nameField = nil }
    }

    @objc private func track(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if notification.name == NSMenu.didBeginTrackingNotification {
            tracking.insert(ObjectIdentifier(menu))
        } else {
            tracking.remove(ObjectIdentifier(menu))
        }
    }

    @objc private func sample(_ timer: Timer) {
        guard let request: CommandRequest = run.read("request"), request.id != lastRequest else { return }
        let step = request.step
        guard step == current || step == remaining.first, run.isArmed, run.acceptsCaller(caller, role: .runner),
              NSApp.isActive, NSApp.modalWindow == nil, run.hosts.count == 1,
              let front = NSWorkspace.shared.frontmostApplication, front == NSRunningApplication.current,
              run.isFixture(front), let main = anchor.window, main.title == run.title, main.isVisible,
              let key = NSApp.keyWindow, key.isVisible, key.isKeyWindow, key.firstResponder != nil,
              key.attachedSheet == nil, (key === main) == step.usesMainWindow else { return }
        if let title = request.menu {
            guard step == current, key === main, let bar = NSApp.mainMenu,
                  let menu = bar.item(withTitle: title)?.submenu, menu.title == title,
                  tracking.contains(ObjectIdentifier(bar)) || tracking.contains(ObjectIdentifier(menu))
            else { return }
        } else if !tracking.isEmpty {
            return
        }
        guard observed(step, main: main, key: key) else { return }
        let rowFrame = step.rowTitle.flatMap { enabledRowFrame($0, in: main) }
        guard step.rowTitle == nil || rowFrame != nil else { return }
        do {
            if step != current {
                try run.record(step.rawValue)
                boardGeneration = board.changeCount
                current = remaining.removeFirst()
            }
            let receipt = CommandReceipt(
                request: request, process: front.processIdentifier, main: main.windowNumber, key: key.windowNumber,
                time: DispatchTime.now().uptimeNanoseconds, rowFrame: rowFrame
            )
            try run.write(receipt, to: "receipt")
            lastRequest = request.id
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        board.clearContents()
    }
}
