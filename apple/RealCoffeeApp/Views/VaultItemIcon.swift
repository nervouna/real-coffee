import AppKit
import RealCoffeeKit
import SwiftUI

struct VaultItemIcon: View {
    let store: VaultStore
    let item: FfiVaultItem
    var listSymbol = false

    @ViewBuilder
    private var glyph: some View {
        let symbol = ApiCredentialPresentation.systemImage(of: item)
        if listSymbol {
            ListSymbol(symbol: symbol, title: ApiCredentialPresentation.typeTitle(of: item))
        } else {
            Image(systemName: symbol)
        }
    }

    var body: some View {
        if let target = store.websiteIconTarget(for: item) {
            WebsiteIcon(store: store, target: target, glyph: glyph)
                .id(target)
                .transition(.identity)
        } else {
            glyph
        }
    }
}

private struct ListSymbol: NSViewRepresentable {
    let symbol: String
    let title: String

    final class Icon: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Icon {
        let view = Icon(frame: .zero)
        view.symbolConfiguration = .init(textStyle: .title3)
        return view
    }

    func updateNSView(_ view: Icon, context: Context) {
        let highlighted = context.environment.backgroundProminence == .increased
        view.contentTintColor = highlighted ? .alternateSelectedControlTextColor : .controlAccentColor
        view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        view.setAccessibilityElement(view.image != nil)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(title)
    }
}

private struct WebsiteIcon<Glyph: View>: View {
    let store: VaultStore
    let target: VaultStore.WebsiteIconTarget
    let glyph: Glyph
    @State private var image: CGImage?

    var body: some View {
        let ready = image == nil && store.websiteIconReady(for: target)
        glyph
            .opacity(image == nil ? 1 : 0)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .renderingMode(.original)
                        .resizable()
                        .scaledToFit()
                }
            }
            .task(id: ready) {
                guard ready, !Task.isCancelled, store.websiteIconReady(for: target),
                      let icon = await store.websiteIcon(for: target.version),
                      !Task.isCancelled, store.websiteIconReady(for: target)
                else { return }
                image = icon
            }
    }
}
