import AppKit
import Darwin
import RealCoffeeKit
import SwiftUI

@main
struct VaultMenuHost: App {
    @NSApplicationDelegateAdaptor(FixtureDelegate.self) private var fixture

    var body: some Scene {
        Window(Text(verbatim: fixture.run.title), id: "main") {
            Group {
                if fixture.store.status == .unlocked {
                    MainVaultView(store: fixture.store, splitViewModel: fixture.model)
                } else {
                    Text("Fixture locked")
                }
            }
            .frame(minWidth: 780, minHeight: 520)
            .background(VaultWindowMarker(marker: fixture.main).allowsHitTesting(false))
            .onChange(of: fixture.model.presentedEditorMode?.id) { _, id in
                guard let mode = fixture.model.presentedEditorMode, mode.id == id, !mode.draft.isEditing,
                      mode.draft.state(for: mode.access, in: fixture.store) == .current else { return }
                if mode.draft.cipherType == .secureNote, mode.id == "create-secureNote" {
                    fixture.run.mark("contextual-note")
                }
                if mode.draft.cipherType == .card, mode.id == "create-card" {
                    fixture.run.mark("toolbar-card")
                }
            }
            .onChange(of: fixture.model.isNewFolderSheetPresented) { _, presented in
                if presented { fixture.run.mark("folder-requested") }
            }
            .onChange(of: fixture.store.items) { _, items in
                if items.filter(\.favorite).map(\.id) == ["second"] {
                    fixture.run.mark("favorite-on-second-only")
                }
            }
            .onChange(of: fixture.store.deletedItems) { _, items in
                if items.map(\.id) == ["first"] { fixture.run.mark("first-trashed") }
            }
            .onChange(of: fixture.store.status) { _, status in
                if status == .locked { fixture.run.mark("locked") }
            }
            .task { await fixture.prepare() }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            VaultCommands(quickAccessShortcut: "⌥Space", showQuickAccess: nil)
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })

        Settings {
            Text("Synthetic settings")
                .frame(width: 360, height: 200)
                .background(VaultWindowMarker(marker: fixture.settings).allowsHitTesting(false))
                .onAppear { fixture.updateFocus() }
        }
    }
}

@MainActor
private final class FixtureDelegate: NSObject, NSApplicationDelegate {
    let run: MenuEvidence
    let main = NSView(frame: .zero)
    let settings = NSView(frame: .zero)
    let store: VaultStore
    let model: VaultSplitViewModel
    private let board: NSPasteboard
    private let trashGate: TrashMoveGate
    private var prepared = false
    private var lastFocus: MenuEvidence.Focus?

    override init() {
        guard let executable = Bundle.main.executableURL,
              let evidence = MenuEvidence(environment: ProcessInfo.processInfo.environment, executable: executable),
              let defaults = UserDefaults(suiteName: evidence.title)
        else { exit(EXIT_FAILURE) }
        run = evidence
        let pasteboard = NSPasteboard(name: .init(rawValue: evidence.title))
        board = pasteboard
        let environment = AppEnvironment(
            keychainService: "io.damao.realcoffee.dev.vault-menu",
            storagePaths: StoragePaths(baseDirectory: evidence.root.appending(path: "vault"), source: .custom)
        )
        let engine = TestVaultEngine()
        let gate = TrashMoveGate()
        gate.open()
        engine.trashMoveGate = gate
        trashGate = gate
        engine.storedItems = [
            TestFixtures.secureNote(id: "first", name: "Apricot", notes: nil),
            TestFixtures.secureNote(id: "second", name: "Berry", notes: nil),
        ]
        store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(environment: environment, backend: TestKeychainBackend()),
            biometricAuthenticator: TestBiometricAuthenticator(available: false),
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            engine: engine,
            engineFactory: { _, _, _, _ in engine },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: RecordingCredentialIdentityStore())
        )
        model = VaultSplitViewModel(userDefaults: defaults)
        super.init()
        model.selectedSection = .secureNotes
        model.selectedItemId = "first"
        _ = VaultMenuTitle.shared
        for name in [
            NSApplication.didUpdateNotification, NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didEndSheetNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification, NSMenu.didEndTrackingNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(updateFocus(_:)), name: name, object: nil)
        }
    }

    func prepare() async {
        guard !prepared else { return }
        prepared = true
        do {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid",
                email: "test@example.invalid",
                masterPassword: UUID().uuidString
            )
        } catch {
            exit(EXIT_FAILURE)
        }
        guard store.status == .unlocked, store.items.count == 2 else { exit(EXIT_FAILURE) }
        guard model.selectedItemId == "first" else { exit(EXIT_FAILURE) }
        run.mark("first-selected")
        NSApp.activate()
        updateFocus()
        run.mark("fixture-ready")
    }

    @objc func updateFocus(_ notification: Notification? = nil) {
        let front: MenuEvidence.Front
        if !NSApp.isActive || NSApp.keyWindow == nil {
            front = .outside
        } else if settings.window === NSApp.keyWindow {
            front = .settings
        } else if let window = main.window, window.title == run.title {
            if let sheet = window.attachedSheet, sheet === NSApp.keyWindow {
                front = .sheet
            } else if window === NSApp.keyWindow, window.attachedSheet == nil {
                front = .main
            } else {
                front = .outside
            }
        } else {
            front = .outside
        }
        let next = MenuEvidence.Focus(
            process: ProcessInfo.processInfo.processIdentifier,
            front: front,
            fullScreen: main.window?.styleMask.contains(.fullScreen) == true,
            trashCalls: trashGate.enteredCount
        )
        if lastFocus != next {
            run.store(next)
            lastFocus = next
        }
        if front == .main, !run.reached("native-keys") {
            inspectMenus()
        }
    }

    private func inspectMenus() {
        guard let bar = NSApp.mainMenu else { return }
        let menus = bar.items.filter { !$0.isHidden }.compactMap(\.submenu)
        let titles = ["Real Coffee", "Vault", "Edit", "View", "Item", "Window", "Help"]
        guard menus.map(\.title) == titles else { return }
        if !run.reached("menu-order") { run.mark("menu-order") }
        guard NSApp.windowsMenu === menus[5], NSApp.helpMenu === menus[6],
              NSApp.servicesMenu?.supermenu === menus[0] else { return }
        let keys: [(Int, String, NSEvent.ModifierFlags)] = [
            (0, ",", .command), (0, "q", .command),
            (1, "n", .command), (1, "n", [.command, .shift]), (1, "w", .command),
            (1, "r", .command), (1, "l", .command),
            (2, "z", .command), (2, "x", .command), (2, "c", .command),
            (2, "v", .command), (2, "a", .command), (2, "f", .command),
            (4, "e", .command), (4, "o", .command), (4, "l", [.command, .option]),
            (5, "g", .command), (5, "m", .command),
        ]
        let commands = menus.flatMap(\.items)
        for (index, key, mask) in keys {
            let matches = commands.filter { item in
                var flags = item.keyEquivalentModifierMask
                if item.keyEquivalent != item.keyEquivalent.lowercased() { flags.insert(.shift) }
                return item.keyEquivalent.lowercased() == key && flags == mask
            }
            guard matches.count == 1, matches.first?.menu === menus[index] else { return }
        }
        run.mark("native-keys")
    }

    func applicationWillTerminate(_ notification: Notification) {
        board.releaseGlobally()
        UserDefaults.standard.removePersistentDomain(forName: run.title)
    }
}
