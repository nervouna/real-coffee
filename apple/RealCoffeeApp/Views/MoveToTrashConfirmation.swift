import RealCoffeeKit
import SwiftUI

extension EnvironmentValues {
    @Entry var vaultDetailAccess: VaultDetailAccess? = nil
}

@MainActor
final class DetailTrashConfirmation {
    private let splitViewModel: VaultSplitViewModel
    let target: VaultSplitViewModel.TrashTarget

    init(splitViewModel: VaultSplitViewModel, target: VaultSplitViewModel.TrashTarget) {
        self.splitViewModel = splitViewModel
        self.target = target
    }

    var pending: PendingTrash? {
        guard splitViewModel.trashTarget == target else { return nil }
        return splitViewModel.pendingTrash
    }

    @discardableResult
    func confirm(store: VaultStore) -> Task<Void, Never>? {
        splitViewModel.confirmTrash(target, store: store)
    }

    func cancel() {
        if splitViewModel.trashTarget == target {
            splitViewModel.cancelTrash()
        }
    }

    @discardableResult
    func dismiss() -> Task<Void, Never> {
        Task { cancel() }
    }
}

@MainActor
@Observable
final class PermanentDeletion {
    struct Request: Equatable {
        let id = UUID()
        let version: VaultStore.ItemVersion
        let detail: VaultDetailAccess?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id
        }

        @MainActor
        func name(in store: VaultStore) -> String? {
            if let detail, !detail.isCurrent { return nil }
            guard store.itemVersion(for: version.itemId) == version,
                  let item = store.publishedItem(for: version.itemId),
                  store.confirmedTrashGeneration(for: item) != nil
            else { return nil }
            return item.name
        }
    }

    private(set) var pending: Request?
    private var latest: UUID?

    @discardableResult
    func stage(
        _ item: FfiVaultItem,
        in store: VaultStore,
        detail: VaultDetailAccess? = nil
    ) -> Request? {
        guard store.confirmedTrashGeneration(for: item) != nil,
              let version = store.itemVersion(for: item.id)
        else { return nil }
        if let detail {
            guard detail.isCurrent, detail.target.version == version else { return nil }
        }
        let request = Request(version: version, detail: detail)
        latest = request.id
        pending = request
        return request
    }

    func presentation(for request: Request?, in store: VaultStore) -> Binding<Bool> {
        Binding(
            get: { self.pending == request && request?.name(in: store) != nil },
            set: { presented in
                guard !presented, let request else { return }
                if request.detail != nil {
                    Task { self.cancel(request) }
                } else {
                    self.cancel(request)
                }
            }
        )
    }

    func cancel(_ request: Request) {
        if pending == request { pending = nil }
    }

    @discardableResult
    func confirm(
        _ request: Request,
        in store: VaultStore,
        using splitViewModel: VaultSplitViewModel
    ) -> Task<Void, Never>? {
        guard pending == request else { return nil }
        pending = nil
        if let detail = request.detail, !detail.belongs(to: splitViewModel) { return nil }
        guard request.name(in: store) != nil else { return nil }
        return splitViewModel.dispatchRemoval(of: request.version, store: store, permanent: true) {
            self.latest == request.id
        }
    }
}

extension ButtonRole {
    static var detailConfirmationCancel: ButtonRole? {
        #if os(iOS)
        if #available(iOS 26, *) {
            return nil
        }
        #endif
        return .cancel
    }
}

extension View {
    func moveToTrashConfirmation(
        _ splitViewModel: VaultSplitViewModel,
        store: VaultStore,
        origin: TrashRequestOrigin,
        detailRequest: Binding<DetailTrashConfirmation?>? = nil
    ) -> some View {
        modifier(MoveToTrashConfirmation(
            splitViewModel: splitViewModel,
            store: store,
            origin: origin,
            detailRequest: detailRequest
        ))
    }
}

private struct MoveToTrashConfirmation: ViewModifier {
    @Bindable var splitViewModel: VaultSplitViewModel
    let store: VaultStore
    let origin: TrashRequestOrigin
    let detailRequest: Binding<DetailTrashConfirmation?>?
    @State private var lastPresented: VaultStore.ItemVersion?

    private var pending: PendingTrash? {
        if let detailRequest {
            return detailRequest.wrappedValue?.pending
        }
        return splitViewModel.pendingTrash.flatMap { $0.origin == origin ? $0 : nil }
    }

    private var titleName: String {
        if let pending { return pending.name }
        guard let lastPresented, store.itemVersion(for: lastPresented.itemId) == lastPresented else { return "" }
        return store.publishedItem(for: lastPresented.itemId)?.name ?? ""
    }

    func body(content: Content) -> some View {
        let confirmation = detailRequest?.wrappedValue
        let target = pending == nil ? nil : splitViewModel.trashTarget
        content
            .onChange(of: target) { _, newValue in
                if let newValue {
                    lastPresented = newValue.version
                } else if let confirmation, detailRequest?.wrappedValue === confirmation {
                    confirmation.cancel()
                    detailRequest?.wrappedValue = nil
                }
            }
            .onDisappear {
                if let target { cancel(target) }
                lastPresented = nil
            }
            .confirmationDialog(
                "Move \"\(titleName)\" to Trash?",
                isPresented: Binding(
                    get: {
                        guard let target else { return false }
                        return splitViewModel.isCurrent(target, store: store)
                    },
                    set: { presented in
                        guard !presented, let target else { return }
                        if let confirmation {
                            confirmation.dismiss()
                        } else if detailRequest == nil {
                            Task { cancel(target) }
                        }
                    }
                ),
                titleVisibility: .visible,
                presenting: target
            ) { target in
                Button("Move to Trash", role: .destructive) {
                    splitViewModel.confirmTrash(target, store: store)
                }
                Button("Cancel", role: confirmation == nil ? .cancel : ButtonRole.detailConfirmationCancel) {
                    cancel(target)
                }
            } message: { _ in
                Text("You can restore it from Trash.")
            }
    }

    private func cancel(_ target: VaultSplitViewModel.TrashTarget) {
        if splitViewModel.trashTarget == target {
            splitViewModel.cancelTrash()
        }
    }
}

struct PermanentDeletionDialog: ViewModifier {
    let deletion: PermanentDeletion
    let store: VaultStore
    let splitViewModel: VaultSplitViewModel

    func body(content: Content) -> some View {
        let request = deletion.pending
        let name = request?.name(in: store)
        content
            .confirmationDialog(
                "Permanently delete \"\(name ?? "")\"?",
                isPresented: deletion.presentation(for: request, in: store),
                titleVisibility: .visible,
                presenting: request
            ) { target in
                Button("Delete Permanently", role: .destructive) {
                    deletion.confirm(target, in: store, using: splitViewModel)
                }
                Button("Cancel", role: ButtonRole.detailConfirmationCancel) {
                    deletion.cancel(target)
                }
            } message: { _ in
                Text("This item will be permanently removed and cannot be recovered.")
            }
            .onChange(of: name) { _, current in
                if current == nil, let request { deletion.cancel(request) }
            }
            .onDisappear {
                if let request { deletion.cancel(request) }
            }
    }
}
