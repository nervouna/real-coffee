import RealCoffeeKit
import SwiftUI

struct iOSRootView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    @Bindable var splitViewModel: VaultSplitViewModel
    @Bindable var lifecycleCoordinator: iOSAppLifecycleCoordinator
    @Bindable var clipboardBanner: ClipboardBannerController
    let userDefaults: UserDefaults

    var body: some View {
        Group {
            switch store.status {
            case .signedOut:
                iOSSignInView(
                    store: store,
                    authViewModel: authViewModel,
                    userDefaults: userDefaults
                )
            case .locked:
                iOSLockView(
                    store: store,
                    authViewModel: authViewModel
                )
            case .unlocked:
                iOSMainTabView(
                    store: store,
                    splitViewModel: splitViewModel,
                    lifecycleCoordinator: lifecycleCoordinator,
                    clipboardBanner: clipboardBanner
                )
            }
        }
        .overlay {
            if lifecycleCoordinator.isPrivacyCoverVisible {
                PrivacyCoverView()
            }
        }
        .onChange(of: store.status) { _, newStatus in
            authViewModel.syncFromStore(store)
            if newStatus == .unlocked {
                authViewModel.saveRememberedAccount(to: userDefaults)
            } else {
                splitViewModel.selectedItemId = nil
                splitViewModel.presentedEditorMode = nil
                splitViewModel.isNewApiKeySheetPresented = false
                clipboardBanner.dismiss()
            }
        }
    }
}
