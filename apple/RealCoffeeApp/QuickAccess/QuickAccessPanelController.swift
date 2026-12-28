import AppKit
import Carbon
import Foundation
import RealCoffeeKit
import SwiftUI

private final class PanelObserverBag: @unchecked Sendable {
    private let center: NotificationCenter
    private var tokens: [NSObjectProtocol] = []

    init(center: NotificationCenter = .default) {
        self.center = center
    }

    func add(_ token: NSObjectProtocol) {
        tokens.append(token)
    }

    deinit {
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

final class QuickAccessPanel: NSPanel {
    var onCancelOperation: (() -> Void)?

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        false
    }

    override func cancelOperation(_ sender: Any?) {
        onCancelOperation?()
    }
}

@MainActor
final class QuickAccessPanelController {
    static let defaultPanelSize = CGSize(width: 620, height: 420)

    private let store: VaultStore
    private let viewModel: QuickAccessViewModel
    private var panel: QuickAccessPanel?
    private var previousFrontmostApp: NSRunningApplication?
    private let observerBag = PanelObserverBag()
    private var keyMonitor: Any?
    private var presentationTask: Task<Void, Never>?

    init(store: VaultStore, viewModel: QuickAccessViewModel) {
        self.store = store
        self.viewModel = viewModel
        self.viewModel.onDismiss = { [weak self] in
            self?.dismiss()
        }
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func toggle() {
        if isVisible {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        let activePanel = ensurePanel()
        capturePreviousFrontmostApp()

        let frame = Self.centeredFrame(panelSize: Self.defaultPanelSize)
        activePanel.setFrame(frame, display: true)
        activePanel.makeKeyAndOrderFront(nil)
        installKeyMonitor(for: activePanel)

        presentationTask?.cancel()
        presentationTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await self.viewModel.prepareForPresentation(store: self.store)
        }
    }

    func dismiss() {
        presentationTask?.cancel()
        presentationTask = nil
        removeKeyMonitor()

        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
        viewModel.handleDidDismiss()

        if let previousFrontmostApp, !previousFrontmostApp.isTerminated {
            previousFrontmostApp.activate()
        }
        previousFrontmostApp = nil
    }

    static func centeredFrame(
        panelSize: CGSize,
        mouseLocation: NSPoint = NSEvent.mouseLocation,
        visibleFrames: [NSRect]? = nil,
        screenFrames: [NSRect]? = nil,
        fallbackVisibleFrame: NSRect? = nil
    ) -> NSRect {
        let resolvedVisibleFrames: [NSRect]
        let resolvedScreenFrames: [NSRect]
        let resolvedFallback: NSRect

        if let visibleFrames, let screenFrames, visibleFrames.count == screenFrames.count {
            resolvedVisibleFrames = visibleFrames
            resolvedScreenFrames = screenFrames
            resolvedFallback = fallbackVisibleFrame
                ?? visibleFrames.first
                ?? NSRect(origin: .zero, size: panelSize)
        } else {
            let screens = NSScreen.screens
            resolvedVisibleFrames = screens.map(\.visibleFrame)
            resolvedScreenFrames = screens.map(\.frame)
            resolvedFallback = fallbackVisibleFrame
                ?? NSScreen.main?.visibleFrame
                ?? screens.first?.visibleFrame
                ?? NSRect(origin: .zero, size: panelSize)
        }

        var targetVisibleFrame = resolvedFallback
        for index in resolvedScreenFrames.indices {
            if NSMouseInRect(mouseLocation, resolvedScreenFrames[index], false) {
                targetVisibleFrame = resolvedVisibleFrames[index]
                break
            }
        }

        let originX = targetVisibleFrame.midX - panelSize.width / 2
        let originY = targetVisibleFrame.midY - panelSize.height / 2
        return NSRect(x: originX, y: originY, width: panelSize.width, height: panelSize.height)
    }

    private func ensurePanel() -> QuickAccessPanel {
        if let existing = panel {
            return existing
        }

        let created = QuickAccessPanel(
            contentRect: NSRect(origin: .zero, size: Self.defaultPanelSize),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        created.level = .floating
        created.isFloatingPanel = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.titleVisibility = .hidden
        created.titlebarAppearsTransparent = true
        created.isMovableByWindowBackground = true
        created.backgroundColor = .clear
        created.isOpaque = false
        created.hasShadow = true
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        created.standardWindowButton(.closeButton)?.isHidden = true
        created.standardWindowButton(.miniaturizeButton)?.isHidden = true
        created.standardWindowButton(.zoomButton)?.isHidden = true

        let hostingView = NSHostingView(
            rootView: QuickAccessView(store: store, viewModel: viewModel)
        )
        hostingView.sizingOptions = []
        created.contentView = hostingView

        created.onCancelOperation = { [weak self] in
            self?.dismiss()
        }

        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: created,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismiss()
            }
        }
        observerBag.add(token)

        panel = created
        return created
    }

    private func capturePreviousFrontmostApp() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        if frontmost?.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousFrontmostApp = frontmost
        } else {
            previousFrontmostApp = nil
        }
    }

    private func installKeyMonitor(for targetPanel: QuickAccessPanel) {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak targetPanel] event in
            guard let self, let targetPanel, event.window === targetPanel else {
                return event
            }
            return self.handleKeyDown(event)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard viewModel.isPresented(in: store) else { return event }
        guard !viewModel.hasInvalidatedReprompt else {
            dismiss()
            return nil
        }
        guard let action = QuickAccessKeyMap.action(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags,
            isUnlocked: store.status == .unlocked,
            repromptPending: viewModel.pendingReprompt != nil
        ) else {
            return event
        }

        switch action {
        case .dismiss:
            dismiss()
        case .submitReprompt:
            let activeStore = store
            let generation = viewModel.repromptGeneration
            Task { @MainActor [viewModel] in
                guard generation == viewModel.repromptGeneration else { return }
                _ = await viewModel.submitRepromptPassword(store: activeStore)
            }
        case .openInMainWindow:
            _ = viewModel.openSelectedInMainWindow(store: store)
        case .copyUsernameOrLabel:
            _ = viewModel.copyUsernameOrLabel(store: store)
        case .copyPrimarySecret:
            _ = viewModel.copyPrimarySecret(store: store)
        case .copyTotp:
            _ = viewModel.copyTotp(store: store)
        case .moveSelectionUp:
            viewModel.moveSelectionUp(in: store)
        case .moveSelectionDown:
            viewModel.moveSelectionDown(in: store)
        case .performPrimaryAction:
            _ = viewModel.performPrimaryAction(store: store)
        }
        return nil
    }
}
