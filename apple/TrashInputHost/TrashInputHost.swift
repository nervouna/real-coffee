import AppKit
import Darwin
import RealCoffeeKit
import SwiftUI

@main
struct TrashInputHost: App {
    @NSApplicationDelegateAdaptor(TrashFixture.self) private var fixture
    @State private var topic = HelpTopic.overview

    var body: some Scene {
        Window(Text(verbatim: fixture.run.title), id: "trash") {
            Group {
                if fixture.store.status == .unlocked {
                    MainVaultView(store: fixture.store, splitViewModel: fixture.model)
                } else {
                    ProgressView()
                }
            }
            .frame(minWidth: 800, minHeight: 540)
            .background(VaultWindowMarker(marker: fixture.anchor).allowsHitTesting(false))
            .task { await fixture.prepare() }
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            VaultCommands(quickAccessShortcut: "⌥Space", showQuickAccess: nil, helpMenu: HelpMenu(topic: $topic) { _ in })
        }
        .environment(\.openURL, OpenURLAction { _ in .discarded })
    }
}

@MainActor
private final class TrashFixture: NSObject, NSApplicationDelegate {
    private enum Barrier: String {
        case foreground, window, mounted, vault, focus, menu, selection, operation, table, rows, hit
    }

    let run: TrashRun
    let anchor = NSView(frame: .zero)
    let model: VaultSplitViewModel
    let store: VaultStore
    private var prepared = false
    private var seeded = false
    private var lastBarrier: Barrier?
    private let engine = TestVaultEngine()
    private let gate = TrashMoveGate()
    private let caller: Int32
    private let board: NSPasteboard
    private let initialClipboard: Int
    private var initialSyncs = 0
    private var next = TrashStage.allCases[...]
    private var current: TrashStage?
    private var lastRequest: UUID?
    private var promptID: UUID?
    private var operation: TrashDeletion?
    private weak var contextMenu: NSMenu?
    private weak var selectedTable: NSTableView?
    private var selectedIndex: Int?

    override init() {
        let env = ProcessInfo.processInfo.environment
        guard let executable = Bundle.main.executableURL, Bundle.main.bundleIdentifier == TrashRun.identifier,
              let session = TrashRun(env, role: .host, executable: executable),
              let raw = env["RC_TRASH_CALLER"], let pid = Int32(raw), session.validRunner(pid),
              let defaults = UserDefaults(suiteName: session.title) else { exit(EXIT_FAILURE) }
        alarm(160)
        run = session
        caller = pid
        let pasteboard = NSPasteboard(name: .init(rawValue: session.title))
        board = pasteboard
        initialClipboard = pasteboard.changeCount
        let environment = AppEnvironment(
            appGroupIdentifier: session.title,
            keychainService: TrashRun.identifier,
            storagePaths: StoragePaths(baseDirectory: session.root.appending(path: "vault"), source: .custom)
        )
        let backend = engine
        backend.storedItems = ["a", "b", "c"].map { id in
            TestFixtures.login(
                id: id, name: id == "a" ? "Hidden" : "Visible \(id)", username: nil, password: nil,
                revisionDate: "2026-12-05T01:00:00.010Z", deletedDate: "2026-12-05T01:00:00Z"
            )
        }
        backend.trashReadGateIndex = 2
        backend.trashReadGate = gate
        store = VaultStore(
            environment: environment,
            keychainStore: KeychainStore(environment: environment, backend: TestKeychainBackend()),
            biometricAuthenticator: TestBiometricAuthenticator(available: false),
            clipboardService: ClipboardService(pasteboard: pasteboard, clearTimeoutSeconds: 0),
            userDefaults: defaults,
            engine: backend,
            engineFactory: { _, _, _, _ in backend },
            credentialIdentitySyncService: CredentialIdentitySyncService(store: RecordingCredentialIdentityStore())
        )
        model = VaultSplitViewModel(userDefaults: defaults)
        super.init()
        store.showWebsiteIcons = false
        _ = VaultMenuTitle.shared
    }

    func prepare() async {
        guard !prepared else { return }
        prepared = true
        do {
            _ = try await store.signIn(
                baseUrl: "https://vault.invalid", email: "trash@example.invalid", masterPassword: UUID().uuidString
            )
            try run.mark("bound")
        } catch {
            exit(EXIT_FAILURE)
        }
        initialSyncs = engine.syncCallCount
        model.bindNavigation(to: store)
        model.selectedSection = .trash
        model.searchQuery = "Visible"
        let center = NotificationCenter.default
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            center.addObserver(self, selector: #selector(track(_:)), name: name, object: nil)
        }
        let timer = Timer(timeInterval: 0.04, target: self, selector: #selector(sample(_:)), userInfo: nil, repeats: true)
        for mode in [RunLoop.Mode.common, .eventTracking, .modalPanel] {
            RunLoop.main.add(timer, forMode: mode)
        }
        NSApp.activate()
    }

    @objc private func track(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu else { return }
        if notification.name == NSMenu.didBeginTrackingNotification {
            contextMenu = menu
        } else if menu === contextMenu {
            contextMenu = nil
        }
    }

    @objc private func sample(_ timer: Timer) {
        guard let request: TrashRequest = run.read("request"), request.id != lastRequest,
              request.stage == current || request.stage == next.first else { return }
        var barrier = Barrier.foreground
        defer {
            if lastRequest != request.id, lastBarrier != barrier {
                try? run.write(barrier.rawValue, to: "barrier")
                lastBarrier = barrier
            }
        }
        guard run.validRunner(caller), run.activeHost(.current), NSApp.isActive, NSApp.modalWindow == nil else { return }
        barrier = .window
        guard let main = anchor.window, main.title == run.title, main.isVisible,
              let key = NSApp.keyWindow, key.isVisible, key.isKeyWindow, key.firstResponder != nil,
              key.attachedSheet == nil else { return }
        barrier = .mounted
        guard let state = model.presentation.menuState, state.marker.window === main else { return }
        barrier = .vault
        guard store.status == .unlocked, model.navigation.isCurrent(in: store), model.selectedSection == .trash,
              model.errorMessage == nil, store.items.isEmpty, !store.showWebsiteIcons,
              board.changeCount == initialClipboard, engine.verifyMasterPasswordCallCount == 0 else { return }
        let stage = request.stage
        barrier = .focus
        if stage.sheet {
            guard main.attachedSheet === key, key.sheetParent === main, let prompt = state.pending,
                  matches(prompt, stage: stage, sheet: key) else { return }
        } else {
            guard key === main, state.mainWindowFocused, state.pending == nil else { return }
        }
        barrier = .menu
        if stage == .context {
            guard let menu = contextMenu, menu.item(withTitle: "Restore (2)")?.isEnabled == true,
                  menu.item(withTitle: "Delete Permanently…")?.isEnabled == true else { return }
        } else if stage == .itemMenu || stage == .vaultMenu {
            let title = stage == .itemMenu ? "Item" : "Vault"
            let action = stage == .itemMenu ? "Delete Permanently…" : "Empty Trash…"
            guard let bar = NSApp.mainMenu, let menu = bar.item(withTitle: title)?.submenu,
                  contextMenu === bar || contextMenu === menu,
                  let item = menu.item(withTitle: action), item.isEnabled, item.keyEquivalent.isEmpty else { return }
        } else if stage == .sidebarMenu {
            guard let menu = contextMenu, menu.item(withTitle: "Empty Trash…")?.isEnabled == true,
                  menu.item(withTitle: "Lock Vault") == nil else { return }
        } else if contextMenu != nil {
            return
        }
        if stage == .filtered, !seeded {
            barrier = .table
            guard let table = model.navigation.viewport.scrollView?.documentView as? NSTableView,
                  table.window === main, table.numberOfRows == 2 else { return }
            barrier = .selection
            let versions = ["b", "c"].compactMap { store.itemVersion(for: $0) }
            guard versions.count == 2, model.containsRows(versions, in: store) else { return }
            seeded = true
            model.selectRows(versions, in: store)
            return
        }
        barrier = .operation
        guard observed(stage) else { return }
        let selectedRow = stage.rowTitle.flatMap { selectedRowFrame($0, in: main, barrier: &barrier) }
        guard stage.rowTitle == nil || selectedRow != nil else { return }
        do {
            if current != stage {
                if stage.sheet { promptID = state.pending?.id }
                try run.mark(stage.rawValue)
                current = next.removeFirst()
            }
            let reply = TrashReceipt(
                request: request, pid: ProcessInfo.processInfo.processIdentifier,
                main: main.windowNumber, key: key.windowNumber, time: DispatchTime.now().uptimeNanoseconds,
                selectedRow: selectedRow
            )
            try run.write(reply, to: "receipt")
            lastRequest = request.id
            if stage == .stopping { gate.open() }
        } catch {
            exit(EXIT_FAILURE)
        }
    }

    private func selectedRowFrame(_ title: String, in window: NSWindow, barrier: inout Barrier) -> CGRect? {
        barrier = .table
        guard let content = window.contentView, let parent = content.superview,
              let list = model.navigation.viewport.scrollView?.documentView as? NSTableView,
              list.window === window, list.isEnabled, !list.isHiddenOrHasHiddenAncestor else { return nil }
        let table: NSTableView
        let index: Int
        barrier = .rows
        if title == "Trash" {
            guard let sidebar = sidebarSelection(in: content, excluding: list) else { return nil }
            table = sidebar.table
            index = sidebar.index
        } else {
            let items = model.filteredItems(in: store)
            guard let row = items.firstIndex(where: { $0.id == "b" }), items[row].name == title,
                  list.numberOfRows == 2, list.selectedRowIndexes == IndexSet([0, 1]) else { return nil }
            table = list
            index = row
        }
        if current?.rowTitle == title {
            guard selectedTable === table, selectedIndex == index else { return nil }
        }
        barrier = .hit
        let row = table.rect(ofRow: index)
        let center = NSPoint(x: row.midX, y: row.midY)
        guard table.visibleRect.contains(row), table.row(at: center) == index,
              let hit = content.hitTest(table.convert(center, to: parent)),
              hit === table || hit.isDescendant(of: table), !(hit is NSButton), !(hit is NSSecureTextField)
        else { return nil }
        let frame = window.convertToScreen(table.convert(row, to: nil))
        guard window.frame.contains(frame) else { return nil }
        selectedTable = table
        selectedIndex = index
        return CGRect(
            x: frame.minX - window.frame.minX, y: window.frame.maxY - frame.maxY,
            width: frame.width, height: frame.height
        )
    }

    private func sidebarSelection(in content: NSView, excluding list: NSTableView) -> (table: NSTableView, index: Int)? {
        var stack = [content]
        var selection: (NSTableView, Int)?
        while let view = stack.popLast() {
            guard !view.isHidden, !view.visibleRect.isEmpty else { continue }
            stack.append(contentsOf: view.subviews)
            guard let label = view as? NativeLabel.Field, label.stringValue == "Trash",
                  let table = label.enclosingScrollView?.documentView as? NSTableView, table !== list else { continue }
            let index = table.row(for: label)
            guard selection == nil, label.isEnabled, table.isEnabled, table.window === content.window,
                  index >= 0, table.selectedRowIndexes == IndexSet(integer: index),
                  table.rect(ofRow: index).contains(label.convert(label.bounds, to: table)) else { return nil }
            selection = (table, index)
        }
        return selection
    }

    private func matches(_ prompt: VaultMenuPrompt, stage: TrashStage, sheet: NSWindow) -> Bool {
        let all = stage == .allPrompt || stage == .vaultPrompt || stage == .sidebarPrompt
        let ids = all ? ["a", "b", "c"] : ["b", "c"]
        let title = all ? "Permanently delete all 3 items in Trash?" : "Permanently delete 2 selected items?"
        guard case .delete(let request) = prompt.action, prompt.isCurrent, request.emptyingTrash == all,
              prompt.message.contains("cannot be undone"), prompt.message.contains("hidden by search") == all,
              request.items.map(\.version.itemId) == ids, request.title(in: store) == title,
              let cancel = sheet.defaultButtonCell?.controlView as? NSButton,
              cancel.title == "Cancel", cancel.isEnabled, !cancel.isHiddenOrHasHiddenAncestor,
              cancel.window === sheet else { return false }
        if current == stage { return promptID == prompt.id }
        return promptID != prompt.id
    }

    private func observed(_ stage: TrashStage) -> Bool {
        switch stage {
        case .filtered, .context, .selectionPrompt, .cancelled, .itemMenu, .itemPrompt, .itemCancelled,
             .vaultMenu, .vaultPrompt, .vaultCancelled, .sidebarMenu, .sidebarPrompt, .sidebarCancelled, .allPrompt:
            return model.listSelection.ids == ["b", "c"] && model.searchQuery == "Visible"
                && Set(model.filteredItems(in: store).map(\.id)) == ["b", "c"]
                && store.deletedItems.map(\.id) == ["a", "b", "c"]
                && engine.trashEvents.isEmpty && store.trashDeletion == nil && !store.isDeletingTrash
                && engine.syncCallCount == initialSyncs && !store.syncInProgress
        case .progress, .stopping, .finished, .dismissed:
            guard gate.enteredCount == 1, engine.trashEvents == [.read("a"), .write("a"), .read("b")] else { return false }
        }
        if stage == .progress, operation == nil { operation = store.trashDeletion }
        guard let operation, operation.total == 3, operation.processed == 1, operation.deleted == 1,
              operation.unprocessed == 2, operation.failed == 0, operation.unknown == 0, operation.skipped == 0,
              !operation.isRefreshing, !operation.refreshFailed else { return false }
        if stage == .progress || stage == .stopping {
            return store.trashDeletion === operation && store.isDeletingTrash && !operation.isFinished
                && operation.isStopping == (stage == .stopping) && engine.syncCallCount == initialSyncs
        }
        guard operation.isFinished, !operation.isStopping, !store.isDeletingTrash, !store.syncInProgress,
              engine.syncCallCount == initialSyncs + 1, store.deletedItems.map(\.id) == ["b", "c"],
              (try? engine.listDeletedItems()) == store.deletedItems else { return false }
        return stage == .finished ? store.trashDeletion === operation : store.trashDeletion == nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.trashDeletion?.stop()
        gate.open()
        board.releaseGlobally()
    }
}
