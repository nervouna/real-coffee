import SwiftUI

extension iOSDetailRowMenu {
    @MainActor
    func visibleValue(_ displayed: @autoclosure () -> String, access: VaultDetailAccess?) -> String? {
        guard access?.canReadFields == true, !isSecret || isRevealed else { return nil }
        return displayed()
    }

    @MainActor
    func buttons(perform: @escaping (Action) -> Void) -> some View {
        ForEach(actions, id: \.self) { action in
            Button(action.title, systemImage: action.systemImage) {
                perform(action)
            }
        }
    }
}

struct iOSDetailRowMenuHandlers {
    var copy: () -> Void
    var toggleReveal: (() -> Void)?
    var showInLargeType: (() -> Void)?
    var copyAssignment: (() -> Void)?
    var isBoundTo: (@MainActor (VaultDetailAccess) -> Bool)?

    @MainActor
    func perform(
        _ action: iOSDetailRowMenu.Action,
        menu: iOSDetailRowMenu,
        access: VaultDetailAccess?,
        openURL: (URL) -> Void
    ) {
        guard let access, access.canReadFields, menu.action(action) != nil else { return }
        if let isBoundTo, !isBoundTo(access) { return }
        switch action {
        case .open:
            if let url = menu.openURL {
                openURL(url)
            }
        case .copy, .copyValue:
            copy()
        case .copyAssignment:
            copyAssignment?()
        case .reveal, .hide:
            toggleReveal?()
        case .showInLargeType:
            showInLargeType?()
        }
    }
}

private struct iOSDetailRowMenuModifier: ViewModifier {
    @Environment(\.detailAccess) private var access
    let menu: iOSDetailRowMenu
    let handlers: iOSDetailRowMenuHandlers
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        menuTarget(content)
            .accessibilityHidden(access?.canReadFields != true)
            .accessibilityMenuAction(menu.action(.open)) { perform(.open) }
            .accessibilityMenuAction(menu.action(.copy)) { perform(.copy) }
            .accessibilityMenuAction(menu.action(.copyValue)) { perform(.copyValue) }
            .accessibilityMenuAction(menu.action(.copyAssignment)) { perform(.copyAssignment) }
            .accessibilityMenuAction(menu.revealToggle) { perform(menu.revealToggle ?? .reveal) }
            .accessibilityMenuAction(menu.action(.showInLargeType)) { perform(.showInLargeType) }
    }

    @ViewBuilder
    private func menuTarget(_ content: Content) -> some View {
        if menu.kind == .variable {
            content.contextMenu {
                if access?.canReadFields == true {
                    menu.buttons(perform: perform)
                }
            } preview: {
                Label("Hidden value", systemImage: "eye.slash")
                    .padding()
            }
        } else {
            content.contextMenu {
                menu.buttons(perform: perform)
            }
        }
    }

    private func perform(_ action: iOSDetailRowMenu.Action) {
        guard let access, access.canReadFields else { return }
        handlers.perform(action, menu: menu, access: access.scope) { openURL($0) }
    }
}

private extension View {
    @ViewBuilder
    func accessibilityMenuAction(
        _ action: iOSDetailRowMenu.Action?,
        perform: @escaping () -> Void
    ) -> some View {
        if let action {
            accessibilityAction(named: Text(action.title), perform)
        } else {
            self
        }
    }
}

extension View {
    func detailRowMenu(_ menu: iOSDetailRowMenu, handlers: iOSDetailRowMenuHandlers) -> some View {
        modifier(iOSDetailRowMenuModifier(menu: menu, handlers: handlers))
    }
}

struct iOSDetailRowTap<Content: View>: View {
    @Environment(\.detailAccess) private var access
    let menu: iOSDetailRowMenu
    let title: String
    let spokenValue: String
    let handlers: iOSDetailRowMenuHandlers
    @ViewBuilder let content: Content
    @Environment(\.openURL) private var openURL

    var body: some View {
        if access?.canReadFields != true {
            EmptyView()
        } else if let action = menu.tapAction {
            Button {
                perform(action)
            } label: {
                content
                    .frame(maxWidth: .infinity, minHeight: iOSLayout.detailActionSize, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(spokenValue)
            .accessibilityHint(hint(for: action))
        } else {
            content
                .frame(maxWidth: .infinity, minHeight: iOSLayout.detailActionSize, alignment: .leading)
                .accessibilityElement(children: .combine)
        }
    }

    private func perform(_ action: iOSDetailRowMenu.Action) {
        guard let access, access.canReadFields else { return }
        handlers.perform(action, menu: menu, access: access.scope) { openURL($0) }
    }

    private func hint(for action: iOSDetailRowMenu.Action) -> String {
        action == .open ? "Opens the address" : "Copies the value"
    }
}
