import Observation
import RealCoffeeKit

@MainActor
@Observable
final class iOSSettingsSync {
    enum Status: Equatable {
        case idle, syncing, complete
        case failed(String)
    }

    private(set) var vault = Status.idle
    private(set) var autoFill = Status.idle

    func canSyncVault(store: VaultStore) -> Bool {
        store.status == .unlocked && !store.syncInProgress && !store.isDeletingTrash && vault != .syncing
    }

    func syncVault(store: VaultStore) async {
        guard canSyncVault(store: store) else { return }
        vault = .syncing
        do {
            _ = try await store.sync()
            vault = .complete
        } catch VaultStoreError.syncAlreadyInProgress {
            vault = .idle
        } catch {
            vault = .failed(AuthViewModel.describeError(error))
        }
    }

    func canSyncAutoFill(store: VaultStore, helper: AutoFillSettingsHelper) -> Bool {
        store.status == .unlocked && helper.isEnabled && !helper.isRefreshing
            && !helper.isRequestingTurnOn && !helper.isOpeningSettings && autoFill != .syncing
    }

    func syncAutoFill(store: VaultStore, helper: AutoFillSettingsHelper) async {
        guard canSyncAutoFill(store: store, helper: helper) else { return }
        autoFill = .syncing
        do {
            try await store.credentialIdentitySyncService.sync(
                items: store.withoutQuarantinedPasskeys(store.items),
                frecency: store.frecency
            )
            await helper.refreshStatus()
            autoFill = helper.isEnabled ? .complete : .idle
        } catch {
            autoFill = helper.isEnabled ? .failed(AuthViewModel.describeError(error)) : .idle
        }
    }

    func clearDisabledFeedback() {
        if autoFill != .syncing { autoFill = .idle }
    }
}
