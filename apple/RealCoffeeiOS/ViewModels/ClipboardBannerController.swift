import Foundation
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class ClipboardBannerController {
    private(set) var copiedLabel: String?
    private(set) var expiresAt: Date?
    private(set) var isVisible: Bool = false
    private var dismissTask: Task<Void, Never>?

    func copySensitive(
        _ value: String,
        label: String,
        forItemId itemId: String? = nil,
        store: VaultStore,
        now: Date = .now
    ) {
        _ = store.copySensitive(value, forItemId: itemId)
        showSensitiveCopy(label: label, store: store, now: now)
    }

    func showSensitiveCopy(label: String, store: VaultStore, now: Date) {
        dismissTask?.cancel()
        copiedLabel = label
        isVisible = true

        let timeout = store.clipboardClearTimeoutSeconds
        if timeout > 0 {
            expiresAt = now.addingTimeInterval(timeout)
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else {
                    return
                }
                self?.dismiss()
            }
        } else {
            expiresAt = nil
            dismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else {
                    return
                }
                self?.dismiss()
            }
        }
    }

    func copyTotp(
        for item: FfiVaultItem,
        timestampSecs: UInt64? = nil,
        store: VaultStore,
        now: Date = .now
    ) throws {
        guard let code = try store.totpCode(for: item, timestampSecs: timestampSecs) else {
            return
        }
        copySensitive(
            code.code,
            label: "TOTP Code",
            forItemId: item.id,
            store: store,
            now: now
        )
    }

    func clearClipboardNow(store: VaultStore) {
        store.clipboardService.clearNow()
        dismiss()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        isVisible = false
        copiedLabel = nil
        expiresAt = nil
    }

    func remainingSeconds(at now: Date = .now) -> Int? {
        guard let expiresAt else {
            return nil
        }
        return max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }
}
