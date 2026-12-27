import RealCoffeeKit
import SwiftUI

@MainActor
final class DetailTrashConfirmation {
    private let splitViewModel: VaultSplitViewModel
    private let requestEpoch: Int
    private let isCurrent: () -> Bool

    init(splitViewModel: VaultSplitViewModel, isCurrent: @escaping () -> Bool) {
        self.splitViewModel = splitViewModel
        requestEpoch = splitViewModel.trashRequestEpoch
        self.isCurrent = isCurrent
    }

    var pending: PendingTrash? {
        guard splitViewModel.trashRequestEpoch == requestEpoch, isCurrent() else {
            return nil
        }
        return splitViewModel.pendingTrash
    }

    @discardableResult
    func confirm(store: VaultStore) -> Task<Void, Never>? {
        guard pending != nil, let target = splitViewModel.takePendingTrash() else {
            return nil
        }
        let session = store.sessionEpoch
        return Task {
            guard store.status == .unlocked, session == store.sessionEpoch else { return }
            await splitViewModel.softDelete(id: target.id, store: store)
        }
    }

    func cancel() {
        if splitViewModel.trashRequestEpoch == requestEpoch {
            splitViewModel.cancelTrash()
        }
    }

    @discardableResult
    func dismiss() -> Task<Void, Never> {
        Task { cancel() }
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
    @State private var lastPresented: PendingTrash?

    private var pending: PendingTrash? {
        if let detailRequest {
            return detailRequest.wrappedValue?.pending
        }
        return splitViewModel.pendingTrash.flatMap { $0.origin == origin ? $0 : nil }
    }

    func body(content: Content) -> some View {
        let confirmation = detailRequest?.wrappedValue
        content
            .onChange(of: pending) { _, newValue in
                if let newValue {
                    lastPresented = newValue
                } else if let confirmation, detailRequest?.wrappedValue === confirmation {
                    confirmation.cancel()
                    detailRequest?.wrappedValue = nil
                }
            }
            .onDisappear {
                confirmation?.cancel()
            }
            .confirmationDialog(
                "Move \"\((pending ?? lastPresented)?.name ?? "")\" to Trash?",
                isPresented: Binding(
                    get: { pending != nil },
                    set: { presented in
                        guard !presented else { return }
                        if let confirmation {
                            confirmation.dismiss()
                        } else if detailRequest == nil {
                            splitViewModel.cancelTrash()
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("Move to Trash", role: .destructive) {
                    if let confirmation {
                        confirmation.confirm(store: store)
                    } else if detailRequest == nil, let pending = splitViewModel.takePendingTrash() {
                        Task {
                            await splitViewModel.softDelete(id: pending.id, store: store)
                        }
                    }
                }
                Button("Cancel", role: confirmation == nil ? .cancel : ButtonRole.detailConfirmationCancel) {
                    confirmation?.cancel()
                }
            } message: {
                Text("You can restore it from Trash.")
            }
    }
}
