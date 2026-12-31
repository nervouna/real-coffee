import AppKit
import Darwin
import RealCoffeeKit
import SwiftUI

@main
struct VaultMenuHost: App {
    @NSApplicationDelegateAdaptor(FixtureDelegate.self) private var fixture
    @Environment(\.openWindow) private var openWindow
    @State private var helpTopic = HelpTopic.overview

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
                fixture.updateFocus()
            }
            .onChange(of: fixture.model.selectedItemId) { _, _ in fixture.updateFocus() }
            .onChange(of: fixture.items) { _, _ in fixture.updateFocus() }
            .onChange(of: fixture.store.status) { _, status in
                if status == .locked { fixture.run.mark("locked") }
                fixture.updateFocus()
            }
            .task { await fixture.prepare() }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            VaultCommands(
                quickAccessShortcut: "⌥Space",
                showQuickAccess: nil,
                helpMenu: HelpMenu(topic: $helpTopic) { openWindow(id: $0) }
            )
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })

        HelpWindows(topic: $helpTopic, quickAccessShortcut: "⌥Space")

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
    private var screen = MenuEvidence.Screen.windowed
    private weak var lastPrompt: NSWindow?
    private var trashPrompts = 0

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
            NSWindow.didExitFullScreenNotification, NSMenu.didBeginTrackingNotification,
            NSMenu.didEndTrackingNotification, NSMenu.didChangeItemNotification,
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

    var items: MenuEvidence.Items {
        if store.status == .locked { return .locked }
        guard store.status == .unlocked, model.selectedSection == .secureNotes else { return .other }
        let favorites = store.items.filter(\.favorite).map(\.id)
        if store.deletedItems.map(\.id) == ["first"], store.items.map(\.id) == ["second"],
           favorites == ["second"], let first = store.deletedItems.first,
           store.confirmedTrashGeneration(for: first) != nil {
            return .trashed
        }
        guard store.deletedItems.isEmpty, store.items.map(\.id).sorted() == ["first", "second"] else { return .other }
        if favorites.isEmpty, model.selectedItemId == "first" { return .initial }
        guard favorites == ["second"] else { return .other }
        return model.selectedItemId == "first" ? .ready : .favorite
    }

    private func frontWindow() -> MenuEvidence.Front {
        guard NSApp.isActive, let key = NSApp.keyWindow, key.isKeyWindow,
              let window = main.window, window.title == run.title else { return .outside }
        if key === settings.window, key.attachedSheet == nil { return .settings }
        guard let sheet = window.attachedSheet else {
            return key === window && NSApp.modalWindow == nil ? .main : .outside
        }
        guard key === sheet, sheet.sheetParent === window, sheet.attachedSheet == nil else { return .outside }
        if model.presentedEditorMode != nil { return .editor }
        if model.isNewFolderSheetPresented { return .folder }
        guard items == .ready, let content = sheet.contentView, hasTrashTitle(in: content) else { return .outside }
        if lastPrompt !== sheet {
            lastPrompt = sheet
            trashPrompts += 1
        }
        return .trash
    }

    private func hasTrashTitle(in view: NSView) -> Bool {
        if let field = view as? NSTextField, field.stringValue == "Move \"Apricot\" to Trash?" { return true }
        return view.subviews.contains { hasTrashTitle(in: $0) }
    }

    private func screenCommand(front: MenuEvidence.Front) -> MenuEvidence.ScreenCommand {
        guard front == .main, let window = main.window, window === NSApp.mainWindow,
              window.isVisible, window.isOnActiveSpace, window.screen != nil else { return .inactive }
        guard !window.collectionBehavior.contains(.fullScreenNone) else { return .unsupported }
        let menus = NSApp.mainMenu?.items.filter { !$0.isHidden && $0.submenu?.title == "View" } ?? []
        guard menus.count == 1, let view = menus.first?.submenu else {
            return menus.isEmpty ? .missing : .ambiguous
        }
        let action = #selector(NSWindow.toggleFullScreen(_:))
        let commands = view.items.filter { item in
            !item.isHidden && (item.action == action || item.title == MenuEvidence.ScreenCommand.enterTitle
                || item.title == MenuEvidence.ScreenCommand.exitTitle)
        }
        guard commands.count == 1, let command = commands.first else {
            return commands.isEmpty ? .missing : .ambiguous
        }
        guard command.action == action else { return .wrongAction }
        let target = NSApp.target(forAction: action, to: command.target, from: command)
        guard let recipient = target as? NSWindow, recipient === window else { return .wrongTarget }
        guard command.isEnabled else { return .disabled }
        switch command.title {
        case MenuEvidence.ScreenCommand.enterTitle: return .enter
        case MenuEvidence.ScreenCommand.exitTitle: return .exit
        default: return .wrongTitle
        }
    }

    private var fullScreenBounds: CGRect? {
        guard screen == .entered, let window = main.window, window.styleMask.contains(.fullScreen),
              window.isVisible, window.isOnActiveSpace, let display = window.screen,
              display === NSScreen.screens.first, display.frame.origin == .zero, window.frame == display.frame
        else { return nil }
        return display.frame
    }

    @objc func updateFocus(_ notification: Notification? = nil) {
        if notification?.name == NSMenu.didChangeItemNotification {
            guard let menu = notification?.object as? NSMenu, menu.title == "View",
                  menu.supermenu === NSApp.mainMenu else { return }
        }
        if let window = notification?.object as? NSWindow, window === main.window {
            if notification?.name == NSWindow.didEnterFullScreenNotification { screen = .entered }
            if notification?.name == NSWindow.didExitFullScreenNotification { screen = .exited }
        }
        let front = frontWindow()
        let currentItems = items
        let next = MenuEvidence.Focus(
            process: ProcessInfo.processInfo.processIdentifier,
            front: front,
            items: currentItems,
            screen: screen,
            fullScreen: main.window?.styleMask.contains(.fullScreen) == true,
            screenCommand: currentItems == .trashed ? screenCommand(front: front) : .inactive,
            fullScreenBounds: fullScreenBounds,
            menuBarVisible: NSMenu.menuBarVisible(),
            trashPrompts: trashPrompts,
            trashCalls: trashGate.enteredCount
        )
        if lastFocus != next {
            run.store(next)
            lastFocus = next
            if next.items == .trashed, next.trashCalls == 1 { run.mark("first-trashed") }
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
            (4, "e", .command), (4, "o", .command),
            (4, "p", .command), (4, "p", [.command, .shift]),
            (5, "g", .command), (5, "m", .command),
        ]
        let commands = menus.flatMap(\.items)
        guard !commands.contains(where: {
            $0.keyEquivalent.lowercased() == "l" && $0.keyEquivalentModifierMask == [.command, .option]
        }) else { return }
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
