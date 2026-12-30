import RealCoffeeKit
import SwiftUI

struct iOSMainTabView: View {
    @Bindable var store: VaultStore
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    @State private var selectedTab: iOSTab = .vault
    @State private var watchtower = VaultSplitViewModel()

    private var tabSelection: Binding<iOSTab> {
        Binding(get: { selectedTab }, set: { next in
            guard selectedTab != next else { return }
            selectedTab.leave(vault: splitViewModel, watchtower: watchtower)
            selectedTab = next
        })
    }

    var body: some View {
        TabView(selection: tabSelection) {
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
                splitViewModel: watchtower,
                clipboardBanner: clipboardBanner
            )
            .id(store.sessionEpoch)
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
        .onDisappear {
            if store.status != .unlocked { watchtower.closeLockedVault() }
        }
        .safeAreaInset(edge: .bottom) {
            ClipboardCountdownBanner(store: store, controller: clipboardBanner)
        }
        .animation(.easeInOut(duration: 0.2), value: clipboardBanner.isVisible)
    }
}
