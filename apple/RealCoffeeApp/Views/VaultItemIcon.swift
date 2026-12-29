import RealCoffeeKit
import SwiftUI

struct VaultItemIcon: View {
    let store: VaultStore
    let item: FfiVaultItem

    var body: some View {
        let glyph = Image(systemName: ApiCredentialPresentation.systemImage(of: item))
        if let target = store.websiteIconTarget(for: item) {
            WebsiteIcon(store: store, target: target, glyph: glyph)
                .id(target)
                .transition(.identity)
        } else {
            glyph
        }
    }
}

private struct WebsiteIcon: View {
    let store: VaultStore
    let target: VaultStore.WebsiteIconTarget
    let glyph: Image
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
