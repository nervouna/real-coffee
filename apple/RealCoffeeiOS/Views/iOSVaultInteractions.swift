import SwiftUI
import UIKit

struct iOSImportWindow: UIViewRepresentable {
    let session: iOSEnvironmentImport

    @MainActor
    struct Owner {
        weak var marker: Marker?
        weak var window: UIWindow?
        weak var scene: UIWindowScene?

        var isCurrent: Bool {
            guard marker != nil, let window, let scene, window.windowScene === scene, !window.isHidden else {
                return false
            }
            return scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive
        }
    }

    final class Marker: UIView {
        weak var session: iOSEnvironmentImport?
        var notificationCenter = NotificationCenter.default

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, let session else { return }
            if let owner = session.owner {
                if owner.marker !== self || owner.window !== window || owner.scene !== window.windowScene { end() }
                return
            }
            guard let scene = window.windowScene else {
                end()
                return
            }
            session.owner = Owner(marker: self, window: window, scene: scene)
            let stop = #selector(leave(_:))
            let center = notificationCenter
            center.addObserver(self, selector: stop, name: UIWindow.didBecomeHiddenNotification, object: window)
            center.addObserver(self, selector: stop, name: UIScene.didDisconnectNotification, object: scene)
            center.addObserver(self, selector: stop, name: UIScene.didEnterBackgroundNotification, object: scene)
        }

        @objc private func leave(_ notification: Notification) {
            end()
        }

        func end() {
            notificationCenter.removeObserver(self, name: UIWindow.didBecomeHiddenNotification, object: nil)
            notificationCenter.removeObserver(self, name: UIScene.didDisconnectNotification, object: nil)
            notificationCenter.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
            if session?.source == nil { session?.close() }
            session = nil
        }
    }

    func makeUIView(context: Context) -> Marker {
        let marker = Marker()
        marker.isUserInteractionEnabled = false
        marker.session = session
        return marker
    }

    func updateUIView(_ marker: Marker, context: Context) {}

    static func dismantleUIView(_ marker: Marker, coordinator: ()) {
        marker.end()
    }
}

struct iOSVaultInteractions: UIViewRepresentable {
    let input: iOSVaultInput
    let isActive: @MainActor () -> Bool
    let present: @MainActor (iOSEnvironmentImport) -> Void
    let showSearch: @MainActor () -> Void
    let highlight: @MainActor (Bool) -> Void
    var readPasteboard: @MainActor () -> [NSItemProvider] = { UIPasteboard.general.itemProviders }

    func makeUIView(context: Context) -> iOSVaultResponder {
        iOSVaultResponder()
    }

    func updateUIView(_ view: iOSVaultResponder, context: Context) {
        view.actions = self
        view.updateFocus()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: iOSVaultResponder, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let height = proposal.height, height.isFinite else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ view: iOSVaultResponder, coordinator: ()) {
        view.detach()
        view.actions = nil
    }
}

final class iOSVaultResponder: UIView, UIDropInteractionDelegate {
    var actions: iOSVaultInteractions?
    private lazy var drop = UIDropInteraction(delegate: self)
    private weak var pending: iOSEnvironmentImport?

    private var owner: iOSVaultInput.Owner {
        guard let window, !window.isHidden, window.windowScene?.activationState == .foregroundActive,
              actions?.isActive() == true else { return .inactive }
        if window.rootViewController?.presentedViewController != nil { return .modal }
        if isFirstResponder { return .vault }
        return window.hasFocusedTextInput ? .textInput : .vault
    }

    private var keyboardOwner: iOSVaultInput.Owner {
        guard isFirstResponder, window?.isKeyWindow == true else { return .inactive }
        return owner
    }

    override var canBecomeFirstResponder: Bool {
        window?.isKeyWindow == true && owner == .vault && actions?.input.isAvailable == true
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        detach()
        guard let window else { return }
        window.addInteraction(drop)
        let center = NotificationCenter.default
        let selector = #selector(resume(_:))
        center.addObserver(self, selector: selector, name: UIWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: selector, name: UIScene.didActivateNotification, object: window.windowScene)
        center.addObserver(self, selector: selector, name: UITextField.textDidEndEditingNotification, object: nil)
        center.addObserver(self, selector: selector, name: UITextView.textDidEndEditingNotification, object: nil)
        let stop = #selector(leaveWindow(_:))
        center.addObserver(self, selector: stop, name: UIWindow.didBecomeHiddenNotification, object: window)
        center.addObserver(self, selector: stop, name: UIScene.didDisconnectNotification, object: window.windowScene)
        updateFocus()
    }

    func detach() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
        center.removeObserver(self, name: UIScene.didActivateNotification, object: nil)
        center.removeObserver(self, name: UITextField.textDidEndEditingNotification, object: nil)
        center.removeObserver(self, name: UITextView.textDidEndEditingNotification, object: nil)
        center.removeObserver(self, name: UIWindow.didBecomeHiddenNotification, object: nil)
        center.removeObserver(self, name: UIScene.didDisconnectNotification, object: nil)
        drop.view?.removeInteraction(drop)
        pending?.vaultDisappeared()
        pending = nil
        if isFirstResponder { resignFirstResponder() }
    }

    @objc private func resume(_ notification: Notification) {
        if let other = (notification.object as? UIView)?.window, other !== window { return }
        Task { @MainActor [weak self] in self?.updateFocus() }
    }

    @objc private func leaveWindow(_ notification: Notification) {
        actions?.highlight(false)
        pending?.leaveVault()
    }

    func updateFocus() {
        if isFirstResponder {
            if actions?.isActive() != true { resignFirstResponder() }
        } else if let sheet = window?.rootViewController?.presentedViewController, sheet.isBeingDismissed {
            _ = sheet.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isFirstResponder, self.canBecomeFirstResponder else { return }
                    self.becomeFirstResponder()
                }
            }
        } else if canBecomeFirstResponder {
            becomeFirstResponder()
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        let owner = keyboardOwner
        guard let input = actions?.input, input.route(.paste, owner: owner) == .importText else { return nil }
        let paste = UIKeyCommand(
            input: "v", modifierFlags: .command, action: #selector(UIResponderStandardEditActions.paste(_:))
        )
        paste.discoverabilityTitle = "Paste as .env"
        guard let route = input.route(.find, owner: owner) else { return [paste] }
        let find = UIKeyCommand(
            input: "f", modifierFlags: .command, action: #selector(UIResponderStandardEditActions.find(_:))
        )
        find.discoverabilityTitle = route == .findVariable ? "Find Variable" : "Search Vault"
        return [paste, find]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(UIResponderStandardEditActions.paste(_:)):
            return actions?.input.route(.paste, owner: keyboardOwner) == .importText
        case #selector(UIResponderStandardEditActions.find(_:)):
            return actions?.input.route(.find, owner: keyboardOwner) != nil
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    override func paste(_ sender: Any?) {
        guard let window, let actions,
              let session = actions.input.paste(owner: keyboardOwner, read: actions.readPasteboard)
        else { return }
        guard self.window === window, actions.isActive() else {
            session.close()
            return
        }
        pending = session
        actions.present(session)
    }

    override func find(_ sender: Any?) {
        guard let actions else { return }
        actions.input.find(owner: keyboardOwner, showVaultSearch: actions.showSearch)
    }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        guard interaction === drop, session.localDragSession == nil, session.items.count == 1 else { return false }
        return actions?.input.canDrop(session.items.map(\.itemProvider), owner: owner) == true
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        let allowed = bounds.contains(session.location(in: self)) && dropInteraction(interaction, canHandle: session)
        actions?.highlight(allowed)
        return UIDropProposal(operation: allowed ? .copy : .forbidden)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: any UIDropSession) {
        actions?.highlight(false)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) {
        actions?.highlight(false)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        actions?.highlight(false)
        guard interaction === drop, session.localDragSession == nil, session.items.count == 1,
              bounds.contains(session.location(in: self)), let actions,
              let flow = actions.input.drop(session.items.map(\.itemProvider), owner: owner)
        else { return }
        pending = flow
        actions.present(flow)
    }
}

private extension UIView {
    var hasFocusedTextInput: Bool {
        if self is any UIKeyInput, isFirstResponder { return true }
        return subviews.contains { $0.hasFocusedTextInput }
    }
}
