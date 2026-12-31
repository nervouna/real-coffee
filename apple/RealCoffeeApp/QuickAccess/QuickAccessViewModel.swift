import Foundation
import Observation
import RealCoffeeKit

enum QuickAccessCopyAction: Equatable, Sendable {
    case primary
    case secret
    case secondary
    case securityCode
    case totp(timestampSecs: UInt64?)

    func accepts(_ field: VaultCopyField) -> Bool {
        switch self {
        case .primary, .secret: field.shortcut == .primary
        case .secondary: field.shortcut == .secondary
        case .securityCode: field == .securityCode
        case .totp: field == .totp
        }
    }
}

struct QuickAccessRepromptRequest: Equatable, Sendable {
    let itemId: String
    let itemName: String
    let action: QuickAccessCopyAction
}

enum QuickAccessCopyNotice {
    case missing
    case failed(VaultCopyField)
    case copied(VaultCopyField)
    case passwordThenTotp

    var message: String {
        switch self {
        case .missing: "No matching field to copy"
        case .failed(let field): "Cannot copy \(field.label)"
        case .copied(let field): "Copied \(field.label)"
        case .passwordThenTotp: "Copied Password. TOTP follows"
        }
    }
}

@MainActor
@Observable
final class QuickAccessViewModel {
    private struct PendingCopy {
        let version: VaultStore.ItemVersion
        let action: QuickAccessCopyAction
        let field: VaultCopyField
        let clipboard: Int
    }

    struct RowTarget {
        let version: VaultStore.ItemVersion
        let presentation: UUID
        let selection: UInt64
        let request: UInt64
        let authority: VaultSplitViewModel.PresentationAuthority?
    }

    struct CommandTarget {
        let presentation: UUID
        let selection: UInt64
        let request: UInt64
        let source: VaultWindowTarget
    }

    enum WebsiteAction: String {
        case verify = "Verify to Open"
        case website = "Open Website"
        case endpoint = "Open Endpoint"

        var label: String {
            switch self {
            case .verify: "Verify to Open"
            case .website: "Website"
            case .endpoint: "Endpoint"
            }
        }
    }

    enum InputField: Hashable {
        case search
        case password
    }

    struct InputTarget: Equatable {
        let field: InputField
        let generation: UInt64
        let session: UInt64
    }

    var searchQuery: String = "" {
        didSet {
            if !oldValue.utf8.elementsEqual(searchQuery.utf8) {
                retireSelection()
            }
        }
    }
    var selectedItemId: String? {
        didSet {
            if oldValue != selectedItemId || !(oldValue ?? "").utf8.elementsEqual((selectedItemId ?? "").utf8) {
                retireSelection()
            }
        }
    }
    var unlockPassword: String = ""
    var isUnlocking: Bool = false
    var errorMessage: String?
    private var notice: (result: QuickAccessCopyNotice, version: VaultStore.ItemVersion)?
    @ObservationIgnored var isSearchFocused = false
    var searchFocusRequestToken: Int = 0
    var passwordFocusRequestToken: Int = 0
    var totpAutoCopyDelaySeconds: TimeInterval = 4.0

    private(set) var hasAttemptedAutoBiometricUnlock: Bool = false
    private(set) var biometricUnlockAttemptCount: Int = 0
    private var presentation: UUID?
    var isPresented: Bool { presentation != nil }
    @ObservationIgnored private weak var activeStore: VaultStore?
    private var pendingCopy: PendingCopy?
    private var inputBlockedUntilPresentation = false
    private(set) var isVerifyingReprompt: Bool = false
    var repromptPassword: String = ""

    var copyNotice: QuickAccessCopyNotice? {
        guard let notice, activeStore?.isCurrentSession(of: notice.version) == true else { return nil }
        return notice.result
    }

    var toastMessage: String? { copyNotice?.message }

    var pendingReprompt: QuickAccessRepromptRequest? {
        guard let pendingCopy, let store = activeStore,
              let item = currentItem(for: pendingCopy.version, store: store)
        else { return nil }
        return QuickAccessRepromptRequest(itemId: item.id, itemName: item.name, action: pendingCopy.action)
    }

    var hasInvalidatedReprompt: Bool {
        inputBlockedUntilPresentation || (pendingCopy != nil && pendingReprompt == nil)
    }

    @ObservationIgnored var onCopyFeedback: (@MainActor () -> Void)?
    var onDismiss: (@MainActor () -> Void)?
    var onCommand: (@MainActor (VaultWindowCommand, CommandTarget) -> Bool)?
    var onOpenWebsite: (@MainActor (URL) -> Void)?
    var onOpenMainWindow: (@MainActor () -> Void)?
    @ObservationIgnored weak var mainModel: VaultSplitViewModel?
    var onPresentation: (@MainActor (VaultPresentationAction, RowTarget) -> Bool)?

    private var totpAutoCopyTask: Task<Void, Never>?
    private(set) var repromptGeneration: UInt64 = 0
    private(set) var selectionGeneration: UInt64 = 0

    private func retireSelection() {
        selectionGeneration &+= 1
        cancelPendingAutoCopyTotp()
        if pendingCopy != nil {
            invalidateReprompt()
        }
    }

    func isPresented(in store: VaultStore) -> Bool {
        isPresented && activeStore === store
    }

    func inputTarget(_ field: InputField, in store: VaultStore) -> InputTarget? {
        guard activeStore === store, !hasInvalidatedReprompt else { return nil }
        switch field {
        case .search:
            guard store.status == .unlocked, pendingCopy == nil else { return nil }
        case .password:
            guard store.status == .locked || pendingCopy != nil else { return nil }
        }
        return InputTarget(field: field, generation: repromptGeneration, session: store.sessionEpoch)
    }

    func isCurrent(_ input: InputTarget, store: VaultStore) -> Bool {
        inputTarget(input.field, in: store) == input
    }

    func rowTarget(for itemId: String, store: VaultStore) -> RowTarget? {
        guard let presentation, activeStore === store, !hasInvalidatedReprompt,
              let version = store.itemVersion(for: itemId)
        else { return nil }
        return RowTarget(
            version: version,
            presentation: presentation,
            selection: selectionGeneration,
            request: repromptGeneration,
            authority: mainModel?.presentationAuthority
        )
    }

    func isCurrent(_ target: RowTarget, store: VaultStore) -> Bool {
        activeStore === store
            && !hasInvalidatedReprompt
            && presentation == target.presentation
            && selectionGeneration == target.selection
            && repromptGeneration == target.request
            && store.itemVersion(for: target.version.itemId) == target.version
    }

    func rowCopyFields(_ target: RowTarget, store: VaultStore) -> [VaultCopyField] {
        guard isCurrent(target, store: store), pendingCopy == nil,
              let item = store.publishedItem(for: target.version.itemId), item.deletedDate == nil else { return [] }
        return VaultCopyField.quickAccessFields(for: item)
    }

    func presentationActions(for target: RowTarget, store: VaultStore) -> [VaultPresentationAction] {
        guard isCurrent(target, store: store), pendingCopy == nil, !isVerifyingReprompt,
              let mainModel, target.authority == mainModel.presentationAuthority,
              mainModel.acceptsPresentation(in: store),
              let item = store.publishedItem(for: target.version.itemId), item.deletedDate == nil else { return [] }
        if mainModel.hasPublishedAccess(to: item, store: store) {
            return VaultPresentationAction.available(for: item, store: store)
        }
        switch item.cipherType {
        case .login, .card: return [.reveal, .largeType]
        case .identity, .secureNote: return [.largeType]
        case .sshKey, .other: return []
        }
    }

    @discardableResult
    func present(
        _ action: VaultPresentationAction,
        target: RowTarget,
        store: VaultStore,
        clickedRow: Bool = false
    ) -> Bool {
        guard presentationActions(for: target, store: store).contains(action) else { return false }
        let selected: RowTarget
        if clickedRow || selectedItemId == nil {
            guard clickedRow || selectedItem(in: store, target: target) != nil,
                  let row = select(target, store: store) else { return false }
            selected = row
        } else {
            selected = target
        }
        guard selectedItemId?.utf8.elementsEqual(selected.version.itemId.utf8) == true,
              selectedItem(in: store, target: selected) != nil else { return false }
        cancelPendingAutoCopyTotp()
        return onPresentation?(action, selected) == true
    }

    private func select(_ target: RowTarget, store: VaultStore) -> RowTarget? {
        let id = target.version.itemId
        guard isCurrent(target, store: store),
              searchResults(in: store).contains(where: { $0.id.utf8.elementsEqual(id.utf8) })
        else { return nil }
        guard pendingCopy == nil else {
            invalidateReprompt()
            return nil
        }
        selectedItemId = id
        guard let current = rowTarget(for: id, store: store), current.version == target.version,
              current.presentation == target.presentation, current.request == target.request
        else { return nil }
        return current
    }

    func selectRow(_ target: RowTarget, store: VaultStore, performPrimary: Bool) {
        guard let selected = select(target, store: store) else { return }
        if performPrimary {
            performPrimaryAction(store: store, target: selected)
        }
    }

    func prepareForPresentation(store: VaultStore) async {
        guard !Task.isCancelled else { return }
        cancelPendingAutoCopyTotp()
        selectionGeneration &+= 1
        activeStore = store
        presentation = UUID()
        resetReprompt()
        searchQuery = ""
        unlockPassword = ""
        errorMessage = nil
        clearCopyNotice()
        hasAttemptedAutoBiometricUnlock = false
        inputBlockedUntilPresentation = false

        switch store.status {
        case .unlocked:
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
            store.recordUserActivity()
        case .locked:
            if store.canUnlockWithBiometrics {
                await triggerAutoBiometricUnlockIfNeeded(store: store)
            } else {
                passwordFocusRequestToken &+= 1
            }
        case .signedOut:
            selectedItemId = nil
        }
    }

    func retireForFocusLoss() {
        inputBlockedUntilPresentation = true
        handleDidDismiss()
    }

    func handleDidDismiss() {
        if hasInvalidatedReprompt {
            inputBlockedUntilPresentation = true
        }
        if isPresented {
            cancelPendingAutoCopyTotp()
        }
        presentation = nil
        unlockPassword = ""
        errorMessage = nil
        hasAttemptedAutoBiometricUnlock = false
        resetReprompt()
    }

    func cancel() {
        guard pendingReprompt != nil else {
            dismiss()
            return
        }
        resetReprompt()
        errorMessage = nil
        searchFocusRequestToken &+= 1
    }

    func dismiss() {
        handleDidDismiss()
        onDismiss?()
    }

    func dismissInvalidatedReprompt(generation: UInt64) {
        guard generation == repromptGeneration, hasInvalidatedReprompt else { return }
        invalidateReprompt()
    }

    private func invalidateReprompt() {
        guard pendingCopy != nil else { return }
        inputBlockedUntilPresentation = true
        dismiss()
    }

    func triggerAutoBiometricUnlockIfNeeded(store: VaultStore) async {
        guard store.status == .locked,
              store.canUnlockWithBiometrics,
              !hasAttemptedAutoBiometricUnlock,
              !isUnlocking
        else {
            return
        }
        hasAttemptedAutoBiometricUnlock = true
        await unlockWithBiometrics(store: store)
    }

    func unlockWithBiometrics(store: VaultStore) async {
        guard !hasInvalidatedReprompt, store.canUnlockWithBiometrics, !isUnlocking else {
            return
        }

        isUnlocking = true
        errorMessage = nil
        biometricUnlockAttemptCount += 1
        defer { isUnlocking = false }

        do {
            try await store.unlockWithBiometrics(reason: "Unlock Real Coffee Quick Access")
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
        } catch let authError as BiometricAuthError {
            switch authError {
            case .cancelled, .userFallback:
                errorMessage = nil
            case .unavailable(let message), .failed(let message):
                errorMessage = message
            }
            passwordFocusRequestToken &+= 1
        } catch {
            errorMessage = AuthViewModel.describeError(error)
            passwordFocusRequestToken &+= 1
        }
    }

    func unlockWithPassword(store: VaultStore) async {
        guard !hasInvalidatedReprompt else { return }
        guard !unlockPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return
        }

        isUnlocking = true
        errorMessage = nil
        defer { isUnlocking = false }

        do {
            try await store.unlockWithPassword(unlockPassword)
            unlockPassword = ""
            hasAttemptedAutoBiometricUnlock = false
            syncSelection(in: store, preferFirst: true)
            searchFocusRequestToken &+= 1
        } catch {
            errorMessage = AuthViewModel.describeError(error)
        }
    }

    @discardableResult
    func submitRepromptPassword(store: VaultStore) async -> Bool {
        guard !isVerifyingReprompt, validateReprompt(in: store) else { return false }
        guard !repromptPassword.isEmpty else {
            errorMessage = "Enter your master password."
            return false
        }
        let generation = repromptGeneration
        isVerifyingReprompt = true
        errorMessage = nil
        defer { endVerification(generation: generation) }

        do {
            try await store.verifyMasterPassword(repromptPassword)
        } catch {
            if generation == repromptGeneration, validateReprompt(in: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return false
        }
        return runPendingCopy(generation: generation, store: store)
    }

    @discardableResult
    func submitRepromptBiometrics(store: VaultStore) async -> Bool {
        guard !isVerifyingReprompt, validateReprompt(in: store) else { return false }
        let generation = repromptGeneration
        isVerifyingReprompt = true
        errorMessage = nil
        defer { endVerification(generation: generation) }

        do {
            try await store.verifyWithBiometrics(reason: "Copy from this item")
        } catch BiometricAuthError.cancelled, BiometricAuthError.userFallback {
            if generation == repromptGeneration {
                _ = validateReprompt(in: store)
            }
            return false
        } catch {
            if generation == repromptGeneration, validateReprompt(in: store) {
                errorMessage = AuthViewModel.describeError(error)
            }
            return false
        }
        return runPendingCopy(generation: generation, store: store)
    }

    private func endVerification(generation: UInt64) {
        if generation == repromptGeneration {
            isVerifyingReprompt = false
        }
    }

    private func currentItem(for version: VaultStore.ItemVersion, store: VaultStore) -> FfiVaultItem? {
        guard activeStore === store, selectedItemId == version.itemId,
              store.itemVersion(for: version.itemId) == version
        else { return nil }
        guard let item = store.publishedItem(for: version.itemId), item.deletedDate == nil else { return nil }
        return item
    }

    private func validateReprompt(in store: VaultStore) -> Bool {
        guard pendingCopy != nil else {
            repromptPassword = ""
            return false
        }
        guard !Task.isCancelled, activeStore === store, pendingReprompt != nil,
              pendingCopy?.clipboard == store.clipboardService.changeCount else {
            invalidateReprompt()
            return false
        }
        return true
    }

    private func runPendingCopy(generation: UInt64, store: VaultStore) -> Bool {
        guard generation == repromptGeneration, let request = pendingCopy else { return false }
        guard !Task.isCancelled, let item = currentItem(for: request.version, store: store),
              request.clipboard == store.clipboardService.changeCount else {
            invalidateReprompt()
            return false
        }
        resetReprompt()
        return finishCopy(request, item: item, store: store)
    }

    func searchResults(in store: VaultStore) -> [FfiVaultItem] {
        guard (activeStore == nil || activeStore === store), store.status == .unlocked else {
            return []
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return store.search(query: trimmed, includeDeleted: false).map(\.item)
    }

    func updateSearchQuery(_ query: String, in store: VaultStore, from input: InputTarget? = nil) {
        guard let current = inputTarget(.search, in: store), input == nil || input == current else { return }
        searchQuery = query
        syncSelection(in: store, preferFirst: true)
    }

    func syncSelection(in store: VaultStore, preferFirst: Bool = false) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        if preferFirst || selectedItemId == nil || !results.contains(where: { $0.id == selectedItemId }) {
            selectedItemId = results.first?.id
        }
    }

    func selectedItem(
        in store: VaultStore,
        matching results: [FfiVaultItem]? = nil,
        target: RowTarget? = nil
    ) -> FfiVaultItem? {
        guard !hasInvalidatedReprompt, activeStore == nil || activeStore === store else { return nil }
        if let target {
            guard pendingCopy == nil, isCurrent(target, store: store) else { return nil }
        }
        let results = results ?? searchResults(in: store)
        guard let id = selectedItemId ?? results.first?.id,
              results.contains(where: { $0.id == id })
        else { return nil }
        if let target, store.itemVersion(for: id) != target.version { return nil }
        return store.publishedItem(for: id)
    }

    func selectedRow(in store: VaultStore) -> RowTarget? {
        guard let item = selectedItem(in: store) else { return nil }
        return rowTarget(for: item.id, store: store)
    }

    func selectImplicitResult(_ target: RowTarget, store: VaultStore) {
        guard selectedItemId == nil, let item = selectedItem(in: store, target: target) else { return }
        selectedItemId = item.id
    }

    func moveSelectionUp(in store: VaultStore) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        guard let currentId = selectedItemId,
              let index = results.firstIndex(where: { $0.id == currentId })
        else {
            selectedItemId = results.first?.id
            return
        }
        let nextIndex = max(index - 1, 0)
        selectedItemId = results[nextIndex].id
    }

    func moveSelectionDown(in store: VaultStore) {
        let results = searchResults(in: store)
        guard !results.isEmpty else {
            selectedItemId = nil
            return
        }
        guard let currentId = selectedItem(in: store, matching: results)?.id,
              let index = results.firstIndex(where: { $0.id == currentId })
        else {
            selectedItemId = results.first?.id
            return
        }
        let nextIndex = min(index + 1, results.count - 1)
        selectedItemId = results[nextIndex].id
    }

    @discardableResult
    func copy(
        _ shortcut: VaultCopyShortcut,
        store: VaultStore,
        target: RowTarget? = nil,
        timestampSecs: UInt64? = nil
    ) -> Bool {
        guard isPresented(in: store), pendingCopy == nil, !hasInvalidatedReprompt else { return false }
        switch shortcut {
        case .primary:
            return copyPrimarySecret(store: store, target: target)
        case .secondary:
            return copyUsernameOrLabel(store: store, target: target)
        case .tertiary:
            if selectedItem(in: store, target: target)?.cipherType == .card {
                return requestCopy(.securityCode, store: store, target: target)
            }
            return copyTotp(store: store, timestampSecs: timestampSecs, target: target)
        }
    }

    @discardableResult
    func copyFromRow(_ shortcut: VaultCopyShortcut, target: RowTarget, store: VaultStore) -> Bool {
        guard let selected = select(target, store: store) else { return false }
        return copy(shortcut, store: store, target: selected)
    }

    @discardableResult
    func performPrimaryAction(store: VaultStore, target: RowTarget? = nil) -> Bool {
        requestCopy(.primary, store: store, target: target)
    }

    @discardableResult
    func copyUsernameOrLabel(store: VaultStore, target: RowTarget? = nil) -> Bool {
        requestCopy(.secondary, store: store, target: target)
    }

    @discardableResult
    func copyPrimarySecret(store: VaultStore, target: RowTarget? = nil) -> Bool {
        requestCopy(.secret, store: store, target: target)
    }

    @discardableResult
    func copyTotp(store: VaultStore, timestampSecs: UInt64? = nil, target: RowTarget? = nil) -> Bool {
        requestCopy(.totp(timestampSecs: timestampSecs), store: store, target: target)
    }

    private func requestCopy(_ action: QuickAccessCopyAction, store: VaultStore, target: RowTarget?) -> Bool {
        guard activeStore === store, !Task.isCancelled else { return false }
        if pendingCopy != nil {
            guard isPresented, target == nil, isVerifyingReprompt, validateReprompt(in: store) else { return false }
        }
        guard let item = selectedItem(in: store, target: target),
              let version = store.itemVersion(for: item.id), item.deletedDate == nil else { return false }
        cancelPendingAutoCopyTotp()
        guard let field = VaultCopyField.quickAccessFields(for: item).first(where: action.accepts) else {
            if pendingCopy == nil {
                notice = (.missing, version)
            }
            return false
        }
        let needsVerification = VaultSplitViewModel.requiresReprompt(item) && field.requiresQuickAccessVerification
        guard pendingCopy == nil || needsVerification else { return false }
        if selectedItemId == nil {
            selectedItemId = item.id
        }
        let request = PendingCopy(
            version: version, action: action, field: field,
            clipboard: pendingCopy?.clipboard ?? store.clipboardService.changeCount
        )
        if needsVerification {
            resetReprompt(to: request)
            errorMessage = nil
            clearCopyNotice()
            passwordFocusRequestToken &+= 1
            return false
        }
        return finishCopy(request, item: item, store: store)
    }

    private func resetReprompt(to request: PendingCopy? = nil) {
        repromptGeneration &+= 1
        isVerifyingReprompt = false
        pendingCopy = request
        repromptPassword = ""
    }

    func clearCopyNotice() {
        notice = nil
    }

    private func report(_ result: QuickAccessCopyNotice, for request: PendingCopy, dismissPanel: Bool) {
        notice = (result, request.version)
        guard dismissPanel else { return }
        dismiss()
        onCopyFeedback?()
    }

    private func finishCopy(_ request: PendingCopy, item: FfiVaultItem, store: VaultStore) -> Bool {
        let selection = selectionGeneration
        let timestamp: UInt64?
        if case .totp(let seconds) = request.action {
            timestamp = seconds
        } else {
            timestamp = nil
        }
        guard store.itemVersion(for: item.id) == request.version, selectedItemId == item.id,
              request.clipboard == store.clipboardService.changeCount else { return false }
        guard let value = request.field.value(in: item, store: store, timestampSecs: timestamp) else {
            report(.failed(request.field), for: request, dismissPanel: VaultSplitViewModel.requiresReprompt(item))
            return false
        }
        let changeCount = store.copySensitive(value, forItemId: item.id)
        let follow = request.action == .primary && request.field == .password && store.autoCopyTotp
            && VaultCopyField.offersTotp(for: item, pendingReprompt: false)
        report(follow ? .passwordThenTotp : .copied(request.field), for: request, dismissPanel: true)
        if follow, selection == selectionGeneration {
            scheduleAutoCopyTotp(version: request.version, store: store, expectedChangeCount: changeCount)
        }
        return true
    }

    func commandTarget(in store: VaultStore, row: RowTarget? = nil) -> CommandTarget? {
        guard let presentation, activeStore === store, let mainModel,
              !hasInvalidatedReprompt, pendingCopy == nil, !isVerifyingReprompt else { return nil }
        if case .bootstrapping = mainModel.presentation.windowPhase { return nil }
        if let row {
            guard isCurrent(row, store: store), row.authority == mainModel.presentationAuthority else { return nil }
        }
        let version = row?.version ?? selectedRow(in: store)?.version
        return CommandTarget(
            presentation: presentation, selection: selectionGeneration, request: repromptGeneration,
            source: VaultWindowTarget(store: store, model: mainModel, version: version)
        )
    }

    private func commandModel(for target: CommandTarget, store: VaultStore) -> VaultSplitViewModel? {
        guard let mainModel, activeStore === store, presentation == target.presentation,
              selectionGeneration == target.selection, repromptGeneration == target.request,
              !hasInvalidatedReprompt, pendingCopy == nil, !isVerifyingReprompt,
              target.source.isCurrent(in: store, model: mainModel) else { return nil }
        if case .bootstrapping = mainModel.presentation.windowPhase { return nil }
        return mainModel
    }

    func websiteAction(for target: CommandTarget, store: VaultStore) -> WebsiteAction? {
        guard let model = commandModel(for: target, store: store), model.acceptsPresentation(in: store),
              let id = target.source.version?.itemId, let item = store.publishedItem(for: id),
              item.deletedDate == nil, item.cipherType == .login else { return nil }
        guard model.hasPublishedAccess(to: item, store: store) else { return .verify }
        guard VaultMenuTarget.website(for: item) != nil else { return nil }
        return item.isApiCredential ? .endpoint : .website
    }

    func canPerform(
        _ command: VaultWindowCommand, target: CommandTarget, store: VaultStore, clickedRow: Bool = false
    ) -> Bool {
        guard let mainModel = commandModel(for: target, store: store) else { return false }
        if store.status != .unlocked {
            return command == .openInMainWindow && !clickedRow
        }
        guard mainModel.acceptsPresentation(in: store) else { return false }
        if command == .create || command == .generator { return !clickedRow }
        guard let id = target.source.version?.itemId, let item = store.publishedItem(for: id),
              item.deletedDate == nil else { return false }
        if !clickedRow {
            let selected = selectedItemId ?? searchResults(in: store).first?.id
            guard selected?.utf8.elementsEqual(id.utf8) == true else { return false }
        }
        return command != .website || websiteAction(for: target, store: store) != nil
    }

    @discardableResult
    func perform(
        _ command: VaultWindowCommand, target: CommandTarget, store: VaultStore, clickedRow: Bool = false
    ) -> Bool {
        guard canPerform(command, target: target, store: store, clickedRow: clickedRow) else { return false }
        var current = target
        if let version = target.source.version {
            let id = version.itemId
            guard searchResults(in: store).contains(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return false }
            if clickedRow || selectedItemId == nil {
                selectedItemId = id
                guard let selected = commandTarget(in: store), selected.source.version == version,
                      canPerform(command, target: selected, store: store) else { return false }
                current = selected
            }
        }
        cancelPendingAutoCopyTotp()
        return onCommand?(command, current) == true
    }

    func hasTotp(_ item: FfiVaultItem) -> Bool {
        VaultCopyField.offersTotp(for: item, pendingReprompt: VaultSplitViewModel.requiresReprompt(item))
    }

    func cancelPendingAutoCopyTotp() {
        totpAutoCopyTask?.cancel()
        totpAutoCopyTask = nil
    }

    func settleAutoCopyTotp() async {
        await totpAutoCopyTask?.value
    }

    private func scheduleAutoCopyTotp(
        version: VaultStore.ItemVersion,
        store: VaultStore,
        expectedChangeCount: Int
    ) {
        let delay = totpAutoCopyDelaySeconds
        guard delay > 0 else {
            return
        }
        totpAutoCopyTask = Task { [weak self, weak store] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else {
                return
            }
            self?.totpAutoCopyTask = nil
            guard let self, let store,
                  store.clipboardService.changeCount == expectedChangeCount,
                  let item = self.currentItem(for: version, store: store)
            else {
                return
            }
            _ = try? store.copyTotpIfEnabled(for: item)
        }
    }
}

private extension VaultCopyField {
    var requiresQuickAccessVerification: Bool {
        switch self {
        case .username, .keyID, .cardholder, .title, .publicKey, .fingerprint: false
        case .password, .credential, .totp, .cardNumber, .securityCode, .email, .name, .note: true
        }
    }
}
