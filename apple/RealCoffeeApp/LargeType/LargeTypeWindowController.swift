import AppKit
import Observation
import RealCoffeeKit
import SwiftUI

final class LargeTypePanel: NSPanel {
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
final class LargeTypeWindowController {
    private let store: VaultStore
    private let viewModel: VaultSplitViewModel
    private(set) var panel: LargeTypePanel?
    private var presented: LargeTypeValue?
    private var resignObserver: NSObjectProtocol?

    init(store: VaultStore, viewModel: VaultSplitViewModel) {
        self.store = store
        self.viewModel = viewModel
        observe()
    }

    private func observe() {
        let value = withObservationTracking {
            viewModel.presentedLargeType(store: store)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observe()
            }
        }
        apply(value)
    }

    private func apply(_ value: LargeTypeValue?) {
        guard value != presented else {
            return
        }
        presented = value
        closePanel()
        if let value {
            openPanel(for: value)
        }
    }

    private func openPanel(for value: LargeTypeValue) {
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let availableWidth = visibleFrame.width * 0.9
        let layout = LargeTypeLayout(
            value: value.value,
            maximumRowLength: LargeTypeMetrics.maximumRowLength(availableWidth: availableWidth)
        )
        let size = LargeTypeMetrics.panelSize(layout: layout, availableWidth: availableWidth, availableHeight: visibleFrame.height * 0.9)
        let frame = NSRect(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )

        let created = LargeTypePanel(
            contentRect: frame,
            styleMask: [.borderless],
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
        created.contentView = NSHostingView(rootView: LargeTypeView(label: value.label, layout: layout))
        created.onCancelOperation = { [weak self] in
            self?.viewModel.dismissLargeType()
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: created,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.viewModel.dismissLargeType()
            }
        }
        panel = created
        created.setFrame(frame, display: true)
        created.makeKeyAndOrderFront(nil)
    }

    private func closePanel() {
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        guard let panel else {
            return
        }
        self.panel = nil
        panel.onCancelOperation = nil
        panel.orderOut(nil)
        panel.contentView = nil
    }
}
