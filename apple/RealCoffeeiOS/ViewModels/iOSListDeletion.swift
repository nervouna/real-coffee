import RealCoffeeKit
import SwiftUI

@MainActor
@Observable
final class iOSListDeletion {
    struct Request: Equatable {
        let sequence: UInt64
        let version: VaultStore.ItemVersion

        @MainActor
        func name(in store: VaultStore) -> String? {
            guard store.itemVersion(for: version.itemId) == version,
                  let item = store.publishedItem(for: version.itemId),
                  item.deletedDate != nil else {
                return nil
            }
            return item.name
        }
    }

    private(set) var pending: Request?
    private var sequence: UInt64 = 0

    @discardableResult
    func stage(_ item: FfiVaultItem, in store: VaultStore) -> Request? {
        guard item.deletedDate != nil, let version = store.itemVersion(matching: item) else { return nil }
        sequence &+= 1
        pending = Request(sequence: sequence, version: version)
        return pending
    }

    func presentation(for request: Request?, in store: VaultStore) -> Binding<Bool> {
        Binding(
            get: { self.pending == request && request?.name(in: store) != nil },
            set: { presented in
                if !presented, let request {
                    self.cancel(request)
                }
            }
        )
    }

    func cancel(_ request: Request) {
        if pending == request {
            pending = nil
        }
    }

    @discardableResult
    func confirm(
        _ request: Request,
        in store: VaultStore,
        using splitViewModel: VaultSplitViewModel
    ) -> Task<Void, Never>? {
        guard pending == request else { return nil }
        pending = nil
        guard request.name(in: store) != nil else { return nil }
        return Task {
            guard !Task.isCancelled, sequence == request.sequence, request.name(in: store) != nil else { return }
            await splitViewModel.deletePermanently(id: request.version.itemId, store: store)
        }
    }
}
