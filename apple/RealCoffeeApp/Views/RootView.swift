import RealCoffeeKit
import SwiftUI

struct RootView: View {
    @Bindable var store: VaultStore
    @Bindable var authViewModel: AuthViewModel
    @Bindable var splitViewModel: VaultSplitViewModel

    var body: some View {
        Group {
            switch store.status {
            case .signedOut:
                SignInView(store: store, authViewModel: authViewModel)
            case .locked:
                LockView(store: store, authViewModel: authViewModel)
            case .unlocked:
                MainVaultView(store: store, splitViewModel: splitViewModel)
            }
        }
        .onChange(of: store.status) { _, newStatus in
            authViewModel.syncFromStore(store)
            if newStatus != .unlocked {
                splitViewModel.selectedItemId = nil
                splitViewModel.presentedEditorMode = nil
                splitViewModel.isNewApiKeySheetPresented = false
            }
        }
    }
}
