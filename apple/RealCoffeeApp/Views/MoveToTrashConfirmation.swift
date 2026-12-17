import RealCoffeeKit
import SwiftUI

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
    @State private var lastPresented: PendingTrash?

    private var pending: PendingTrash? {
        splitViewModel.pendingTrash.flatMap { $0.origin == origin ? $0 : nil }
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: pending) { _, newValue in
                if let newValue { lastPresented = newValue }
            }
            .confirmationDialog(
                "Move \"\((pending ?? lastPresented)?.name ?? "")\" to Trash?",
                isPresented: Binding(
                    get: { pending != nil },
                    set: { if !$0 { splitViewModel.cancelTrash() } }
                ),
                titleVisibility: .visible
            ) {
                Button("Move to Trash", role: .destructive) {
                    if let pending = splitViewModel.takePendingTrash() {
                        Task {
                            await splitViewModel.softDelete(id: pending.id, store: store)
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You can restore it from Trash.")
            }
    }
}
