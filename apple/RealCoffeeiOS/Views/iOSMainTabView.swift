import RealCoffeeKit
import SwiftUI

enum iOSTab: Hashable {
    case vault
    case generator
    case watchtower
    case settings
}

struct iOSMainTabView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    @State private var selectedTab: iOSTab = .vault

    var body: some View {
        TabView(selection: $selectedTab) {
            iOSVaultListView(
                store: store,
                splitViewModel: splitViewModel,
                clipboardBanner: clipboardBanner,
                lifecycleCoordinator: lifecycleCoordinator,
                selectedTab: $selectedTab
            )
            .tabItem {
                Label("Vault", systemImage: "lock.rectangle.stack")
            }
            .tag(iOSTab.vault)

            iOSGeneratorView(
                store: store,
                clipboardBanner: clipboardBanner
            )
            .tabItem {
                Label("Generator", systemImage: "wand.and.stars")
            }
            .tag(iOSTab.generator)

            iOSWatchtowerView(
                store: store,
                splitViewModel: splitViewModel,
                clipboardBanner: clipboardBanner
            )
            .tabItem {
                Label("Watchtower", systemImage: "shield.lefthalf.filled")
            }
            .tag(iOSTab.watchtower)

            iOSSettingsView(
                store: store,
                splitViewModel: splitViewModel,
                lifecycleCoordinator: lifecycleCoordinator,
                clipboardBanner: clipboardBanner
            )
            .tabItem {
                Label("Settings", systemImage: "gearshape")
            }
            .tag(iOSTab.settings)
        }
        .onAppear {
            splitViewModel.refreshUsageSnapshot(in: store)
        }
        .safeAreaInset(edge: .bottom) {
            ClipboardCountdownBanner(store: store, controller: clipboardBanner)
        }
        .animation(.easeInOut(duration: 0.2), value: clipboardBanner.isVisible)
    }
}
