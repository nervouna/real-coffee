import SwiftUI

struct iOSDetailRowMenuHandlers {
    var copy: () -> Void
    var toggleReveal: (() -> Void)?
    var showInLargeType: (() -> Void)?
}

private struct iOSDetailRowMenuModifier: ViewModifier {
    let menu: iOSDetailRowMenu
    let handlers: iOSDetailRowMenuHandlers
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        content
            .contextMenu {
                ForEach(menu.actions, id: \.self) { action in
                    Button(action.title, systemImage: action.systemImage) {
                        perform(action)
                    }
                }
            }
            .accessibilityMenuAction(menu.action(.open)) { perform(.open) }
            .accessibilityMenuAction(menu.action(.copy)) { perform(.copy) }
            .accessibilityMenuAction(menu.revealToggle) { perform(menu.revealToggle ?? .reveal) }
            .accessibilityMenuAction(menu.action(.showInLargeType)) { perform(.showInLargeType) }
    }

    private func perform(_ action: iOSDetailRowMenu.Action) {
        switch action {
        case .open:
            if let url = menu.openURL {
                openURL(url)
            }
        case .copy:
            handlers.copy()
        case .reveal, .hide:
            handlers.toggleReveal?()
        case .showInLargeType:
            handlers.showInLargeType?()
        }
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
