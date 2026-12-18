import Foundation
import RealCoffeeKit

@MainActor
struct iOSSshKeyActions {
    let store: VaultStore
    let splitViewModel: VaultSplitViewModel
    let clipboardBanner: ClipboardBannerController
    let item: FfiVaultItem

    var revealedPrivateKey: String? {
        splitViewModel.revealedSshPrivateKey(of: item, store: store)
    }

    func revealPrivateKey() async -> Bool {
        await splitViewModel.revealSshPrivateKey(of: item, store: store)
    }

    func hidePrivateKey() {
        splitViewModel.hideSshPrivateKey()
    }

    func copyPrivateKeyWithoutRevealing() async {
        if revealedPrivateKey != nil {
            copyPrivateKey()
            return
        }
        guard let key = await splitViewModel.sshPrivateKeyForCopy(of: item, store: store) else {
            return
        }
        clipboardBanner.copySensitive(key, label: "Private Key", forItemId: item.id, store: store)
    }

    func copyPublicKey() {
        copy(item.sshKey?.publicKey, label: "Public Key")
    }

    func copyFingerprint() {
        copy(item.sshKey?.keyFingerprint, label: "Fingerprint")
    }

    func copyPrivateKey() {
        copy(revealedPrivateKey, label: "Private Key")
    }

    private func copy(_ value: String?, label: String) {
        guard item.cipherType == .sshKey,
              splitViewModel.isRevealed(item, store: store),
              let value,
              !value.isEmpty
        else {
            return
        }
        clipboardBanner.copySensitive(value, label: label, forItemId: item.id, store: store)
    }
}
