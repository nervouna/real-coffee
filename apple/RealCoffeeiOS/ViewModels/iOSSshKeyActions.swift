import Foundation
import RealCoffeeKit

@MainActor
struct iOSSshKeyActions {
    let store: VaultStore
    let splitViewModel: VaultSplitViewModel
    let clipboardBanner: ClipboardBannerController
    private let target: VaultSplitViewModel.DetailTarget?

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        clipboardBanner: ClipboardBannerController,
        item: FfiVaultItem
    ) {
        self.init(
            store: store,
            splitViewModel: splitViewModel,
            clipboardBanner: clipboardBanner,
            target: VaultDetailAccess(store: store, model: splitViewModel, item: item)?.target
        )
    }

    init(
        store: VaultStore,
        splitViewModel: VaultSplitViewModel,
        clipboardBanner: ClipboardBannerController,
        target: VaultSplitViewModel.DetailTarget?
    ) {
        self.store = store
        self.splitViewModel = splitViewModel
        self.clipboardBanner = clipboardBanner
        self.target = target
    }

    var item: FfiVaultItem? {
        guard let target, splitViewModel.isRevealed(target, store: store) else { return nil }
        return splitViewModel.selectedItem(in: store)
    }

    var revealedPrivateKey: String? {
        guard let target else { return nil }
        return splitViewModel.revealedSshPrivateKey(for: target, store: store)
    }

    func revealPrivateKey() async -> Bool {
        guard let item else { return false }
        return await splitViewModel.revealSshPrivateKey(of: item, store: store)
    }

    func hidePrivateKey() {
        guard let target else { return }
        splitViewModel.hideSshPrivateKey(for: target)
    }

    func copyPrivateKeyWithoutRevealing() async {
        if revealedPrivateKey != nil {
            copyPrivateKey()
            return
        }
        guard let target, let item, let key = await splitViewModel.sshPrivateKeyForCopy(of: item, store: store),
              !Task.isCancelled, splitViewModel.isRevealed(target, store: store)
        else {
            return
        }
        clipboardBanner.copySensitive(key, label: "Private Key", forItemId: item.id, store: store)
    }

    func copyPublicKey() {
        copy(item?.sshKey?.publicKey, label: "Public Key")
    }

    func copyFingerprint() {
        copy(item?.sshKey?.keyFingerprint, label: "Fingerprint")
    }

    func copyPrivateKey() {
        copy(revealedPrivateKey, label: "Private Key")
    }

    private func copy(_ value: String?, label: String) {
        guard let item, item.cipherType == .sshKey,
              let value,
              !value.isEmpty
        else {
            return
        }
        clipboardBanner.copySensitive(value, label: label, forItemId: item.id, store: store)
    }
}
