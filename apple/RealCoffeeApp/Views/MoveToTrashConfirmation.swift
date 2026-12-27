import RealCoffeeKit
import SwiftUI

extension EnvironmentValues {
    @Entry var vaultDetailAccess: VaultDetailAccess? = nil
}

extension View {
    func moveToTrashConfirmation(
        _ splitViewModel: VaultSplitViewModel,
        store: VaultStore,
        origin: TrashRequestOrigin
    ) -> some View {
        modifier(MoveToTrashConfirmation(splitViewModel: splitViewModel, store: store, origin: origin))
    }
}

private struct MoveToTrashConfirmation: ViewModifier {
    @Bindable var splitViewModel: VaultSplitViewModel
    let store: VaultStore
    let origin: TrashRequestOrigin

    private var pending: PendingTrash? {
        splitViewModel.pendingTrash.flatMap { $0.origin == origin ? $0 : nil }
    }

    func body(content: Content) -> some View {
        let target = pending == nil ? nil : splitViewModel.trashTarget
        return content
            .confirmationDialog(
                "Move \"\(pending?.name ?? "")\" to Trash?",
                isPresented: Binding(
                    get: {
                        guard let target else { return false }
                        return splitViewModel.isCurrent(target, store: store)
                    },
                    set: { presented in
                        guard !presented, let target else { return }
                        if splitViewModel.trashTarget == target {
                            splitViewModel.cancelTrash()
                        }
                    }
                ),
                titleVisibility: .visible,
                presenting: target
            ) { target in
                Button("Move to Trash", role: .destructive) {
                    splitViewModel.confirmTrash(target, store: store)
                }
                Button("Cancel", role: .cancel) {
                    if splitViewModel.trashTarget == target {
                        splitViewModel.cancelTrash()
                    }
                }
            } message: { _ in
                Text("You can restore it from Trash.")
            }
    }
}
