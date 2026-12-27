import RealCoffeeKit
import SwiftUI

@MainActor
@Observable
final class iOSListDeletion {
    struct Request: Equatable {
        let sequence: UInt64
        let storeID: ObjectIdentifier
        let session: UInt64
        let itemGeneration: UInt64
        let itemID: String
        let revision: String?
        let deletedDate: String

        @MainActor
        func name(in store: VaultStore) -> String? {
            guard ObjectIdentifier(store) == storeID, store.status == .unlocked,
                  store.sessionEpoch == session,
                  store.itemGeneration(for: itemID) == itemGeneration,
                  let item = store.deletedItems.first(where: { $0.id == itemID }),
                  item.revisionDate == revision, item.deletedDate == deletedDate else {
                return nil
            }
            return item.name
        }
    }

    private(set) var pending: Request?
    private var sequence: UInt64 = 0

    @discardableResult
    func stage(_ item: FfiVaultItem, in store: VaultStore) -> Request? {
        guard store.status == .unlocked, let deletedDate = item.deletedDate,
              let generation = store.itemGeneration(for: item.id),
              store.deletedItems.contains(item) else { return nil }
        sequence &+= 1
        pending = Request(
            sequence: sequence,
            storeID: ObjectIdentifier(store),
            session: store.sessionEpoch,
            itemGeneration: generation,
            itemID: item.id,
            revision: item.revisionDate,
            deletedDate: deletedDate
        )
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
            await splitViewModel.deletePermanently(id: request.itemID, store: store)
        }
    }
}
