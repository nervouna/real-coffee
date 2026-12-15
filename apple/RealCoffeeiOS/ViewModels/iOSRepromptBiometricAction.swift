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
    let item: FfiVaultItem
    let biometryType: LABiometryType

    var offer: Offer? {
        guard store.canVerifyWithBiometrics else {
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
        guard offer != nil else {
            return false
        }
        return await splitViewModel.submitRepromptBiometrics(for: item, store: store)
    }
}
