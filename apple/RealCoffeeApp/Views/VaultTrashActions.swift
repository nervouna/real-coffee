import AppKit
import RealCoffeeKit
import SwiftUI

struct EmptyTrashButton: View {
    let menu: VaultMenuContext?

    var body: some View {
        let request = menu?.emptyTrashTarget
        Button("Empty Trash…", role: .destructive) {
            guard let menu, let request else { return }
            menu.requestPermanentDeletion(request, event: NSApp.currentEvent)
        }
        .disabled(request == nil)
    }
}

struct VaultTrashStatus: View {
    let menu: VaultMenuContext

    var body: some View {
        if let deletion = menu.store.trashDeletion {
            VStack(alignment: .leading, spacing: 6) {
                if deletion.isFinished {
                    HStack(alignment: .top) {
                        Text(summary(deletion))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("Dismiss") { menu.store.dismissTrashDeletion(deletion) }
                    }
                    if deletion.refreshFailed {
                        Text("Trash may be out of date. Sync the vault to check the result.")
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    let count = "\(deletion.processed) of \(deletion.total) processed"
                    HStack {
                        Text(count).monospacedDigit()
                        Spacer()
                        if deletion.isRefreshing {
                            Text("Syncing…")
                        } else {
                            Button(deletion.isStopping ? "Stopping…" : "Stop") {
                                deletion.stop()
                            }
                            .disabled(deletion.isStopping)
                            .accessibilityIdentifier("StopTrashDeletion")
                        }
                    }
                    ProgressView(value: Double(deletion.processed), total: Double(deletion.total))
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Permanent deletion")
                        .accessibilityValue(count)
                        .accessibilityIdentifier("TrashDeletionProgress")
                    Text("Completed deletions cannot be undone. An item already being deleted may finish after Stop.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .font(.callout)
            .padding(10)
            Divider()
        }
    }

    private func summary(_ deletion: TrashDeletion) -> String {
        var counts = ["\(deletion.deleted) deleted"]
        if deletion.skipped > 0 { counts.append("\(deletion.skipped) skipped") }
        if deletion.failed > 0 { counts.append("\(deletion.failed) failed") }
        if deletion.unknown > 0 { counts.append("\(deletion.unknown) unknown") }
        if deletion.unprocessed > 0 { counts.append("\(deletion.unprocessed) unprocessed") }
        return counts.joined(separator: ", ") + "."
    }
}
