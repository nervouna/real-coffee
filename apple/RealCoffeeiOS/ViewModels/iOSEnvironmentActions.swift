import Foundation
import RealCoffeeKit

@MainActor
struct iOSEnvironmentActions {
    let note: EnvironmentNote
    let access: iOSDetailAccess
    let clipboardBanner: ClipboardBannerController

    var isAvailable: Bool {
        access.canReadFields && isBound(to: access.scope)
    }

    var canExport: Bool {
        guard isAvailable, let item = access.item, item.cipherType == .secureNote, item.deletedDate == nil else {
            return false
        }
        return access.splitViewModel.presentedEditorMode == nil && access.splitViewModel.pendingTrash == nil
    }

    private func isBound(to candidate: VaultDetailAccess) -> Bool {
        candidate.belongs(to: access.splitViewModel) && note.matches(candidate, model: access.splitViewModel)
    }

    func rows(matching query: String = "") -> [EnvironmentNote.Row] {
        guard isAvailable else { return [] }
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return note.rows }
        return note.rows.filter { $0.name.localizedCaseInsensitiveContains(key) }
    }

    @discardableResult
    func copy(_ target: EnvironmentNote.Copy, now: Date = .now) -> Bool {
        guard isAvailable, note.copy(target) else { return false }
        let label = switch target {
        case .value: "Value"
        case .assignment: "Assignment"
        case .all: "Configuration"
        }
        clipboardBanner.showSensitiveCopy(label: label, store: access.store, now: now)
        return true
    }

    func handlers(for row: EnvironmentNote.Row) -> iOSDetailRowMenuHandlers {
        let line = row.id
        let revealed = row.value != nil
        return iOSDetailRowMenuHandlers(
            copy: { copy(.value(line)) },
            toggleReveal: {
                guard isAvailable else { return }
                note.toggle(line, ifRevealed: revealed)
            },
            copyAssignment: { copy(.assignment(line)) },
            isBoundTo: isBound(to:)
        )
    }
}
