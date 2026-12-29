import AppKit
import Carbon
import Observation
import RealCoffeeKit
import SwiftUI

extension VaultStore {
    func lockFromPanel() {
        let session = sessionEpoch
        Task {
            guard status == .unlocked, sessionEpoch == session else { return }
            try? await lock()
        }
    }
}

final class LargeTypePanel: NSPanel {
    enum Command {
        case previous
        case next
        case copy
        case lock
    }

    var onCancelOperation: (() -> Void)?
    fileprivate var onCommand: ((Command) -> Void)?

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelOperation?()
    }

    func route(_ event: NSEvent) -> NSEvent? {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if event.windowNumber != windowNumber {
                cancelOperation(nil)
            }
            return event
        case .keyDown:
            guard event.windowNumber == windowNumber, attachedSheet == nil, NSApp.modalWindow == nil,
                  let onCommand else { return event }
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if let action = VaultPresentationAction.matching(event.charactersIgnoringModifiers, modifiers: flags) {
                if action == .largeType, !event.isARepeat { cancelOperation(nil) }
                return nil
            }
            if flags == [.command], event.charactersIgnoringModifiers?.lowercased() == "l" {
                if !event.isARepeat { onCommand(.lock) }
                return nil
            }
            if flags == [.command], event.charactersIgnoringModifiers?.lowercased() == "c" {
                onCommand(.copy)
                return nil
            }
            guard flags.isEmpty else { return event }
            switch Int(event.keyCode) {
            case kVK_LeftArrow, kVK_UpArrow:
                onCommand(.previous)
            case kVK_RightArrow, kVK_DownArrow:
                onCommand(.next)
            case kVK_Escape:
                cancelOperation(nil)
            default:
                return event
            }
            return nil
        default:
            return event
        }
    }
}

private final class LargeTypeEventMonitor {
    private let token: Any

    @MainActor
    init?(panel: LargeTypePanel) {
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak panel] event in
            guard let panel, panel.isKeyWindow else { return event }
            return panel.route(event)
        }
        guard let monitor else { return nil }
        token = monitor
    }

    deinit {
        NSEvent.removeMonitor(token)
    }
}

@MainActor
final class LargeTypeWindowController: NSObject {
    private let store: VaultStore
    private let viewModel: VaultSplitViewModel
    private let now: @MainActor () -> UInt64
    private let show: @MainActor (LargeTypePanel) -> Void
    private(set) var panel: LargeTypePanel?
    private var presentedId: UUID?
    private var monitor: LargeTypeEventMonitor?

    init(
        store: VaultStore,
        viewModel: VaultSplitViewModel,
        now: @escaping @MainActor () -> UInt64 = { UInt64(max(0, Date.now.timeIntervalSince1970)) },
        show: @escaping @MainActor (LargeTypePanel) -> Void = { $0.makeKeyAndOrderFront(nil) }
    ) {
        self.store = store
        self.viewModel = viewModel
        self.now = now
        self.show = show
        super.init()
        observe()
    }

    private func observe() {
        let page = withObservationTracking {
            viewModel.largeTypePage(store: store)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observe()
            }
        }
        guard let page else {
            dismiss()
            return
        }
        guard page.presentationId != presentedId else { return }
        closePanel()
        openPanel(for: page)
    }

    func presentFromQuickAccess(_ page: VaultSplitViewModel.LargeTypePage) {
        guard viewModel.largeTypePage(store: store) == page, presentedId != page.presentationId else { return }
        closePanel()
        openPanel(for: page, quickAccess: true)
    }

    private func openPanel(for page: VaultSplitViewModel.LargeTypePage, quickAccess: Bool = false) {
        if !quickAccess, let state = viewModel.presentation.menuState,
           !state.mainWindowFocused || state.blocksPresentation {
            viewModel.dismissLargeType()
            return
        }
        guard let content = viewModel.largeTypeContent(on: page, store: store, timestampSecs: now()) else {
            viewModel.dismissLargeType()
            return
        }
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let availableWidth = visibleFrame.width * 0.9
        let grid = LargeTypeGrid(value: content.field.value, isTotp: page.isTotp, width: availableWidth)
        let size = LargeTypeMetrics.panelSize(
            layout: grid.layout,
            availableWidth: availableWidth,
            availableHeight: visibleFrame.height * 0.9,
            multipleFields: page.count > 1,
            grouped: page.isTotp
        )
        let frame = NSRect(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        let created = LargeTypePanel(
            contentRect: frame,
            styleMask: quickAccess ? [.borderless, .nonactivatingPanel] : [.borderless],
            backing: .buffered,
            defer: false
        )
        created.sharingType = .none
        created.level = .floating
        created.isFloatingPanel = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = true
        created.collectionBehavior = [.fullScreenAuxiliary, .transient]
        if quickAccess { created.collectionBehavior.insert(.canJoinAllSpaces) }
        let id = page.presentationId
        let hosting = NSHostingView(rootView: LargeTypeView(
            store: store, model: viewModel, presentationId: id, width: size.width, now: now
        ))
        hosting.sizingOptions = []
        created.contentView = hosting
        created.onCancelOperation = { [weak self] in
            guard let self, self.presentedId == id else { return }
            self.dismiss()
        }
        created.onCommand = { [weak self] command in
            guard let self, self.presentedId == id,
                  let current = self.viewModel.largeTypePage(store: self.store), current.presentationId == id
            else { return }
            switch command {
            case .lock:
                self.viewModel.retirePresentation()
                self.store.lockFromPanel()
                self.dismiss()
            case .copy:
                self.viewModel.copyLargeType(on: current, store: self.store, timestampSecs: self.now())
            case .previous, .next:
                self.viewModel.cycleLargeType(from: current, forward: command == .next, store: self.store)
            }
        }
        panel = created
        viewModel.presentation.largeTypePanel = created
        presentedId = id
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(endPresentation(_:)), name: name, object: created)
        }
        created.setFrame(frame, display: true)
        show(created)
        guard panel === created, created.isVisible else { return }
        if quickAccess, !created.isKeyWindow {
            dismiss()
            return
        }
        center.addObserver(
            self, selector: #selector(endPresentation(_:)), name: NSApplication.didResignActiveNotification, object: NSApp
        )
        monitor = LargeTypeEventMonitor(panel: created)
        if monitor == nil {
            dismiss()
        }
    }

    @objc private func endPresentation(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window !== panel { return }
        dismiss()
    }

    private func dismiss() {
        guard let presentedId else { return }
        if viewModel.largeTypePresentationId == presentedId {
            viewModel.dismissLargeType()
        }
        closePanel()
    }

    private func closePanel() {
        guard let panel else { return }
        self.panel = nil
        if viewModel.presentation.largeTypePanel === panel {
            viewModel.presentation.largeTypePanel = nil
        }
        presentedId = nil
        NotificationCenter.default.removeObserver(self)
        monitor = nil
        panel.onCancelOperation = nil
        panel.onCommand = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }
}
