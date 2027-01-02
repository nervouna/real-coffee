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
        let confirmation = ClipboardCountdownBanner(store: store, controller: clipboardBanner)
        TabView(selection: tabSelection) {
            iOSVaultListView(
                store: store,
                splitViewModel: splitViewModel,
                clipboardBanner: clipboardBanner,
                lifecycleCoordinator: lifecycleCoordinator,
                selectedTab: $selectedTab
            )
            .modifier(confirmation)
            .tabItem {
                Label("Vault", systemImage: "lock.rectangle.stack")
            }
            .tag(iOSTab.vault)

            iOSGeneratorView(
                store: store,
                clipboardBanner: clipboardBanner
            )
            .modifier(confirmation)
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
            .modifier(confirmation)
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
            .modifier(confirmation)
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
    }
}
