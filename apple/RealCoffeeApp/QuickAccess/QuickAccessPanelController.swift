import AppKit
import Carbon
import Foundation
import Observation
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

    private enum Presentation: Equatable {
        case showing(UUID)
        case retired(UUID)
    }

    private let store: VaultStore
    private let viewModel: QuickAccessViewModel
    private weak var largeTypeController: LargeTypeWindowController?
    private var panel: QuickAccessPanel?
    private var previousFrontmostApp: NSRunningApplication?
    private(set) var copyPanel: QuickAccessCopyPanel?
    private var copyPanelTask: Task<Void, Never>?
    private let observerBag = PanelObserverBag()
    private var keyMonitor: Any?
    private var presentation: Presentation?
    private var presentationTask: Task<Void, Never>?

    init(
        store: VaultStore,
        viewModel: QuickAccessViewModel,
        mainModel: VaultSplitViewModel? = nil,
        largeTypeController: LargeTypeWindowController? = nil
    ) {
        self.store = store
        self.viewModel = viewModel
        self.largeTypeController = largeTypeController
        viewModel.mainModel = mainModel
        viewModel.onCommand = { [weak self] command, target in
            self?.transfer(command, target: target) == true
        }
        viewModel.onPresentation = { [weak self] action, target in
            self?.transfer(action, target: target) == true
        }
        self.viewModel.onDismiss = { [weak self] in
            self?.dismiss()
        }
        viewModel.onCopyFeedback = { [weak self] in
            self?.showCopyFeedback()
        }
    }

    private func showCopyFeedback() {
        guard presentation == nil, !viewModel.isPresented else { return }
        let notice = withObservationTracking {
            viewModel.copyNotice
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.hideCopyFeedback()
            }
        }
        guard let notice else { return }
        let feedback = QuickAccessCopyPanel(notice: notice, screen: panel?.screen)
        copyPanel = feedback
        copyPanelTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            viewModel.clearCopyNotice()
        }
        feedback.orderFrontRegardless()
    }

    private func hideCopyFeedback() {
        copyPanelTask?.cancel()
        copyPanelTask = nil
        copyPanel?.orderOut(nil)
        copyPanel = nil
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
        let id = beginPresentation()
        let activePanel = ensurePanel()
        capturePreviousFrontmostApp()

        let frame = Self.centeredFrame(panelSize: Self.defaultPanelSize)
        activePanel.setFrame(frame, display: true)
        activePanel.makeKeyAndOrderFront(nil)
        guard presentation == .showing(id) else { return }
        installKeyMonitor(for: activePanel)

        presentationTask = Task { @MainActor [weak self] in
            guard let self, self.presentation == .showing(id) else { return }
            await self.viewModel.prepareForPresentation(store: self.store)
        }
    }

    @discardableResult
    func beginPresentation() -> UUID {
        viewModel.clearCopyNotice()
        let id = UUID()
        presentation = .showing(id)
        presentationTask?.cancel()
        viewModel.cancelPendingAutoCopyTotp()
        viewModel.mainModel?.retirePresentation()
        if viewModel.isPresented {
            viewModel.retireForFocusLoss()
        }
        return id
    }

    func retireForFocusLoss() -> (@MainActor () -> Void)? {
        guard case .showing(let id) = presentation else { return nil }
        presentation = .retired(id)
        presentationTask?.cancel()
        viewModel.retireForFocusLoss()
        return { [weak self] in
            guard let self, self.presentation == .retired(id) else { return }
            self.dismiss()
        }
    }

    func dismiss(restoreFocus: Bool = true) {
        let appToRestore: NSRunningApplication?
        if restoreFocus, case .showing = presentation, panel?.isKeyWindow == true {
            appToRestore = previousFrontmostApp
        } else {
            appToRestore = nil
        }
        presentation = nil
        previousFrontmostApp = nil
        presentationTask?.cancel()
        presentationTask = nil
        removeKeyMonitor()

        if let panel, panel.isVisible {
            panel.orderOut(nil)
        }
        if restoreFocus {
            viewModel.handleDidDismiss()
        } else {
            viewModel.retireForFocusLoss()
        }

        if let appToRestore, !appToRestore.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == NSRunningApplication.current.processIdentifier {
            appToRestore.activate()
        }
    }

    private var ownsFocus: Bool {
        guard case .showing = presentation, NSApp.modalWindow == nil, panel?.attachedSheet == nil else { return false }
        return panel == nil || panel?.isKeyWindow == true
    }

    private func transfer(_ command: VaultWindowCommand, target: QuickAccessViewModel.CommandTarget) -> Bool {
        guard ownsFocus, let model = viewModel.mainModel,
              viewModel.canPerform(command, target: target, store: store) else { return false }
        let source = target.source
        dismiss(restoreFocus: false)
        guard presentation == nil, !viewModel.isPresented, viewModel.selectionGeneration == target.selection,
              viewModel.mainModel === model, source.isCurrent(in: store, model: model),
              NSApp.modalWindow == nil else { return false }
        if store.status == .unlocked {
            guard model.acceptsPresentation(in: store) else { return false }
            if command == .website, let id = source.version?.itemId,
               let item = store.publishedItem(for: id), model.hasPublishedAccess(to: item, store: store) {
                guard let address = VaultMenuTarget.website(for: item), let open = viewModel.onOpenWebsite else {
                    return false
                }
                store.recordUserActivity()
                open(address)
                return true
            }
            model.presentation.handoff = .init(destination: .window(command, source))
        }
        guard let open = viewModel.onOpenMainWindow else {
            model.presentation.handoff = nil
            return false
        }
        open()
        return true
    }

    private func transfer(_ action: VaultPresentationAction, target: QuickAccessViewModel.RowTarget) -> Bool {
        guard ownsFocus, let model = viewModel.mainModel,
              viewModel.presentationActions(for: target, store: store).contains(action)
        else { return false }
        dismiss(restoreFocus: false)
        let id = target.version.itemId
        guard presentation == nil, !viewModel.isPresented, viewModel.selectionGeneration == target.selection,
              viewModel.mainModel === model, model.presentationAuthority == target.authority,
              model.acceptsPresentation(in: store),
              store.itemVersion(for: id) == target.version, NSApp.modalWindow == nil else { return false }
        model.openItemFromQuickAccess(id: id, in: store)
        guard let access = VaultDetailAccess(store: store, model: model, id: id),
              access.target.version == target.version else { return false }
        if action == .largeType, access.canReadFields {
            guard let largeTypeController else { return false }
            model.showSelectedItemInLargeType(store: store)
            guard let page = model.largeTypePage(store: store) else { return false }
            largeTypeController.presentFromQuickAccess(page)
            return true
        }
        guard let open = viewModel.onOpenMainWindow else { return false }
        model.presentation.handoff = .init(
            destination: .detail(action.command, access.target, requiresVerification: !access.canReadFields)
        )
        open()
        return true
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
            guard let self, self.ownsFocus else { return }
            self.viewModel.cancel()
        }

        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: created,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let finishRetirement = self?.retireForFocusLoss() else { return }
                Task { @MainActor in
                    finishRetirement()
                }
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
            guard let self, let targetPanel, event.window === targetPanel, targetPanel.isKeyWindow,
                  targetPanel.attachedSheet == nil, NSApp.modalWindow == nil else {
                return event
            }
            return self.routeKeyDown(event, responder: targetPanel.firstResponder)
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func routeCopy(_ shortcut: VaultCopyShortcut, event: NSEvent, responder: NSResponder?) -> NSEvent? {
        let isFieldEditor = (responder as? NSTextView)?.isFieldEditor == true
        guard viewModel.isPresented(in: store), viewModel.inputTarget(.search, in: store) != nil,
              viewModel.isSearchFocused == isFieldEditor,
              VaultCopyFocus.allows(responder, quickSearch: viewModel.isSearchFocused),
              viewModel.selectedItemId != nil || !(responder is any NSTextInputClient),
              let target = viewModel.selectedRow(in: store)
        else { return event }
        if !event.isARepeat {
            viewModel.copy(shortcut, store: store, target: target)
        }
        return nil
    }

    func routeKeyDown(_ event: NSEvent, responder: NSResponder?) -> NSEvent? {
        guard event.type == .keyDown, ownsFocus, viewModel.isPresented(in: store) else { return event }
        guard !viewModel.hasInvalidatedReprompt else {
            dismiss()
            return nil
        }
        let isReturn = event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)
        if isReturn, viewModel.pendingReprompt != nil,
           !event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty { return nil }
        if let text = responder as? NSTextView, text.hasMarkedText(), !event.modifierFlags.contains(.command) {
            return event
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
            if !event.isARepeat { viewModel.cancel() }
        case .submitReprompt:
            guard !event.isARepeat else { return nil }
            let activeStore = store
            let generation = viewModel.repromptGeneration
            Task { @MainActor [viewModel] in
                guard generation == viewModel.repromptGeneration else { return }
                _ = await viewModel.submitRepromptPassword(store: activeStore)
            }
        case .window(let command):
            if store.status == .unlocked, !VaultCopyFocus.allows(responder, quickSearch: viewModel.isSearchFocused) {
                return event
            }
            guard !event.isARepeat, let target = viewModel.commandTarget(in: store) else { return nil }
            viewModel.perform(command, target: target, store: store)
        case .copy(let shortcut):
            return routeCopy(shortcut, event: event, responder: responder)
        case .present(let action):
            guard viewModel.inputTarget(.search, in: store) != nil,
                  VaultCopyFocus.allows(responder, quickSearch: viewModel.isSearchFocused),
                  let target = viewModel.selectedRow(in: store)
            else { return event }
            if !event.isARepeat {
                viewModel.present(action, target: target, store: store)
            }
        case .lock:
            guard !event.isARepeat else { return nil }
            store.lockFromPanel()
            dismiss()
        case .moveSelectionUp:
            viewModel.moveSelectionUp(in: store)
        case .moveSelectionDown:
            viewModel.moveSelectionDown(in: store)
        case .performPrimaryAction:
            guard VaultCopyFocus.allows(responder, quickSearch: viewModel.isSearchFocused) else { return event }
            guard !event.isARepeat, let target = viewModel.selectedRow(in: store) else { return nil }
            viewModel.performPrimaryAction(store: store, target: target)
        }
        return nil
    }
}
