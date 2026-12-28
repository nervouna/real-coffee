import Foundation
import LocalAuthentication
import RealCoffeeKit

@MainActor
struct iOSRepromptBiometricAction {
    struct Offer: Equatable {
        let title: String
        let systemImage: String
    }

    let store: VaultStore
    let splitViewModel: VaultSplitViewModel
    let biometryType: LABiometryType
    private let target: VaultSplitViewModel.DetailTarget?

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        item: FfiVaultItem,
        biometryType: LABiometryType
    ) {
        self.init(
            store: store,
            splitViewModel: splitViewModel,
            biometryType: biometryType,
            target: VaultDetailAccess(store: store, model: splitViewModel, item: item)?.target
        )
    }

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        biometryType: LABiometryType,
        target: VaultSplitViewModel.DetailTarget?
    ) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.biometryType = biometryType
        self.target = target
    }

    var offer: Offer? {
        guard let target, splitViewModel.isCurrent(target, store: store),
              !splitViewModel.isRevealed(target, store: store), store.canVerifyWithBiometrics
        else {
            return nil
        }
        switch biometryType {
        case .faceID:
            return Offer(title: "Use Face ID", systemImage: "faceid")
        case .touchID:
            return Offer(title: "Use Touch ID", systemImage: "touchid")
        default:
            return nil
        }
    }

    func run() async -> Bool {
        guard offer != nil, let item = splitViewModel.selectedItem(in: store) else {
            return false
        }
        return await splitViewModel.submitRepromptBiometrics(for: item, store: store)
    }
}
