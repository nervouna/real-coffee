import AppKit
import RealCoffeeKit
import SwiftUI
import UniformTypeIdentifiers

extension NSWindow {
    func unlinkVaultResponder(_ target: NSResponder) {
        var predecessor: NSResponder = self
        while let responder = predecessor.nextResponder {
            if responder === target {
                predecessor.nextResponder = target.nextResponder
                return
            }
            predecessor = responder
        }
    }
}

final class VaultImportMarker: NSView {
    weak var importer: VaultImportResponder? {
        didSet {
            guard oldValue !== importer else { return }
            oldValue?.connect(to: nil)
            if let window { importer?.connect(to: window) }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        importer?.connect(to: window)
    }
}

struct VaultImportBridge: NSViewRepresentable {
    let menu: VaultMenuContext

    func makeCoordinator() -> VaultImportResponder {
        VaultImportResponder(menu: menu)
    }

    func makeNSView(context: Context) -> VaultImportMarker {
        let marker = menu.state.marker
        marker.importer = context.coordinator
        return marker
    }

    func updateNSView(_ marker: VaultImportMarker, context: Context) {
        context.coordinator.update(menu)
    }

    static func dismantleNSView(_ marker: VaultImportMarker, coordinator: VaultImportResponder) {
        if marker.importer === coordinator { marker.importer = nil }
    }
}

final class VaultImportResponder: NSResponder, NSUserInterfaceValidations {
    private var menuContext: VaultMenuContext
    private let pasteboard: @MainActor () -> NSPasteboard
    private weak var window: NSWindow?
    private var pending: UUID?

    init(menu: VaultMenuContext, pasteboard: @escaping @MainActor () -> NSPasteboard = { .general }) {
        self.menuContext = menu
        self.pasteboard = pasteboard
        super.init()
    }

    required init?(coder: NSCoder) { return nil }

    func update(_ next: VaultMenuContext) {
        if menuContext.store !== next.store || menuContext.model !== next.model || menuContext.state !== next.state {
            invalidate()
        }
        menuContext = next
    }

    func connect(to next: NSWindow?) {
        invalidate()
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
            window.unlinkVaultResponder(self)
        }
        nextResponder = nil
        window = next
        guard let next else { return }
        nextResponder = next.nextResponder
        next.nextResponder = self
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(lostWindow(_:)), name: name, object: next)
        }
    }

    @objc private func lostWindow(_ notification: Notification) {
        invalidate()
    }

    func invalidate() {
        pending = nil
    }

    private var acceptsPaste: Bool {
        guard let window, window === menuContext.state.marker.window, menuContext.isAvailable else { return false }
        return !(window.firstResponder is NSText) && !(window.firstResponder is NSTextField)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(paste(_:)) && acceptsPaste
    }

    @objc func paste(_ sender: Any?) {
        guard acceptsPaste, let request = begin() else { return }
        let board = pasteboard()
        let generation = board.changeCount
        guard let items = board.pasteboardItems, items.count == 1, let item = items.first,
              !item.types.contains(.fileURL), !item.types.contains(.URL),
              let bytes = item.data(forType: .string),
              generation == board.changeCount, acceptsPaste else { return }
        request.finish(bytes, from: .paste)
    }

    func begin() -> Request? {
        guard let window, window === menuContext.state.marker.window, menuContext.isAvailable,
              let account = menuContext.store.keyHandoffAccount else { return nil }
        let id = UUID()
        pending = id
        return Request(
            owner: self, window: window, id: id, menu: menuContext, account: account,
            editor: menuContext.model.editorGeneration, authority: menuContext.model.presentationAuthority,
            sidebarSelection: menuContext.model.sidebarSelectionGeneration
        )
    }

    @MainActor
    struct Request {
        fileprivate weak var owner: VaultImportResponder?
        fileprivate weak var window: NSWindow?
        fileprivate let id: UUID
        fileprivate let menu: VaultMenuContext
        fileprivate let account: KeychainAccountMetadata
        fileprivate let editor: UInt64
        fileprivate let authority: VaultSplitViewModel.PresentationAuthority
        fileprivate let sidebarSelection: UInt64

        private var current: Bool {
            guard let owner, owner.pending == id, let window, owner.window === window,
                  window === menu.state.marker.window, menu.isAvailable,
                  menu.store.keyHandoffAccount == account, menu.model.editorGeneration == editor,
                  menu.model.presentationAuthority == authority,
                  menu.model.sidebarSelectionGeneration == sidebarSelection else { return false }
            return true
        }

        func load(_ url: URL) async {
            guard current else { return }
            let bytes = await Task.detached(priority: .userInitiated) { EnvironmentImport.read(url) }.value
            if let bytes { finish(bytes, from: .file) }
        }

        func finish(_ bytes: Data, from origin: EnvironmentImport.Origin) {
            guard current else { return }
            owner?.pending = nil
            guard let source = EnvironmentImport.source(bytes, from: origin) else { return }
            menu.createEnvironmentNote(source)
        }
    }
}

@MainActor
struct VaultEnvironmentDrop: DropDelegate {
    let menu: VaultMenuContext

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.fileURL]) && menu.isAvailable
    }

    func performDrop(info: DropInfo) -> Bool {
        guard validateDrop(info: info) else { return false }
        return accept(info.itemProviders(for: [.item]))
    }

    func accept(_ providers: [NSItemProvider]) -> Bool {
        let type = UTType.fileURL.identifier
        guard providers.count == 1, let provider = providers.first,
              provider.hasItemConformingToTypeIdentifier(type), menu.isAvailable,
              let request = menu.state.marker.importer?.begin() else { return false }
        provider.loadItem(forTypeIdentifier: type, options: nil) { item, error in
            guard error == nil else { return }
            let url = item as? URL ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            guard let url else { return }
            Task { @MainActor in await request.load(url) }
        }
        return true
    }
}
