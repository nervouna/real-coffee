import AppKit
import Observation
import RealCoffeeKit

@MainActor
@Observable
final class ItemEditorSession: Identifiable {
    enum Action: Equatable {
        case save, cancel, lock, generator, addWebsite, addField
    }

    struct GeneratorRequest: Identifiable, Equatable {
        let id = UUID()
        let selection: Int
    }

    let store: VaultStore
    let draft: ItemEditorViewModel
    let access: VaultDetailAccess?
    let marker = NSView(frame: .zero)
    let generatorMarker = NSView(frame: .zero)

    private let model: VaultSplitViewModel
    private let initialType: FfiCipherType
    private let initialFolder: String?
    private let focused: @MainActor (NSView) -> Bool
    @ObservationIgnored weak var sourceEditor: EnvironmentSourceTextView?
    private var pendingGenerator: GeneratorRequest?
    private(set) var confirmation: UUID?
    private(set) var submitting = false

    init(
        store: VaultStore,
        model: VaultSplitViewModel,
        mode: ItemEditorMode,
        initialFolderId: String? = nil,
        focused: @escaping @MainActor (NSView) -> Bool = { marker in
            guard let window = marker.window else { return false }
            return NSApp.isActive && NSApp.keyWindow === window && window.isKeyWindow
                && window.attachedSheet == nil && NSApp.modalWindow == nil
        }
    ) {
        mode.draft.bind(to: store)
        mode.draft.setInitialFolder(initialFolderId)
        self.store = store
        self.model = model
        draft = mode.draft
        access = mode.access
        initialType = mode.draft.cipherType
        initialFolder = mode.draft.folderId
        self.focused = focused
    }

    private var presented: Bool {
        model.presentedEditorMode?.draft === draft
    }

    var draftState: DraftState {
        guard presented, access?.belongs(to: model) != false else { return .expired }
        return draft.state(for: access, in: store)
    }

    var hasChanges: Bool {
        let initial: ItemEditorViewModel
        if let item = draft.existingItem ?? draft.duplicateSource(in: store) {
            initial = ItemEditorViewModel(editing: item)
        } else if draft.isApiCredential {
            initial = ItemEditorViewModel(creatingApiCredential: initialFolder)
        } else {
            initial = ItemEditorViewModel(creating: initialType, folderId: initialFolder)
        }
        return !draft.matches(initial)
    }

    var generator: GeneratorRequest? {
        guard let pendingGenerator, pendingGenerator.selection == model.detailRevealEpoch,
              draftState == .current, draft.cipherType == .login else { return nil }
        return pendingGenerator
    }

    var websiteTitle: String? {
        guard draftState == .current, draft.cipherType == .login else { return nil }
        return draft.isApiCredential ? "Add Endpoint" : "Add Website"
    }

    private var idle: Bool {
        !submitting && !draft.isSaving && confirmation == nil && generator == nil
    }

    private var canSave: Bool {
        guard draft.canSave else { return false }
        guard let folder = draft.selectedDestination else { return true }
        return !store.syncInProgress && store.folderChoice(id: folder) != nil
    }

    func permits(_ action: Action) -> Bool {
        switch action {
        case .lock: draftState != .expired
        case .cancel: idle && draftState != .expired
        case .save: idle && draftState == .current && canSave
        case .generator, .addWebsite: idle && draftState == .current && draft.cipherType == .login
        case .addField: idle && draftState == .current
        }
    }

    func accepts(_ action: Action) -> Bool {
        guard permits(action) else { return false }
        if focused(marker) { return true }
        guard action == .lock else { return false }
        if generator != nil { return focused(generatorMarker) }
        guard confirmation != nil, let sheet = marker.window?.attachedSheet else { return false }
        return NSApp.isActive && NSApp.keyWindow === sheet && sheet.isKeyWindow
    }

    func lock() async {
        guard accepts(.lock) else { return }
        try? await store.lock()
        stateChanged()
    }

    @discardableResult
    func save() -> Task<Void, Never>? {
        guard accepts(.save), sourceEditor?.hasMarkedText() != true else { return nil }
        submitting = true
        let selection = model.detailRevealEpoch
        return Task {
            defer { submitting = false }
            guard !Task.isCancelled, focused(marker), selection == model.detailRevealEpoch,
                  draftState == .current, canSave, sourceEditor?.hasMarkedText() != true else { return }
            let result = await draft.saveIfCurrent(
                access: access,
                store: store,
                onSaved: { [self] saved in
                    guard presented, store.itemVersion(matching: saved) != nil else { return }
                    model.selectedItemId = saved.id
                },
                dismiss: { [self] in close() }
            )
            if draft.isDuplicate, draft.isClosed, presented {
                if access?.isCurrent == true { model.endDetailReveal() }
                close()
            }
            if result == nil, draftState == .current, draft.errorMessage == nil {
                draft.errorMessage = "Save could not be confirmed. Check the vault before trying again."
            }
        }
    }

    func cancel() {
        guard accepts(.cancel) else { return }
        requestDismissal()
    }

    func requestDismissal() {
        if draftState == .expired {
            close()
        } else if idle {
            if hasChanges {
                confirmation = UUID()
            } else {
                close()
            }
        }
    }

    @discardableResult
    func dismissPrompt(_ request: UUID) -> Task<Void, Never> {
        Task { keepEditing(request) }
    }

    func keepEditing(_ request: UUID) {
        guard confirmation == request else { return }
        confirmation = nil
    }

    func discard(_ request: UUID) {
        guard confirmation == request else { return }
        close()
    }

    private func close() {
        sourceEditor?.detach()
        confirmation = nil
        pendingGenerator = nil
        if presented { model.presentedEditorMode = nil }
    }

    func stateChanged() {
        if draftState == .expired {
            close()
        } else if draftState != .current {
            if !draftState.showsDraft { sourceEditor?.detach() }
            pendingGenerator = nil
        }
    }

    func addWebsite() {
        guard accepts(.addWebsite) else { return }
        draft.addLoginUri()
    }

    func addField(secret: Bool = false) {
        guard accepts(.addField) else { return }
        draft.addCustomField(secret: secret)
    }

    func openGenerator() {
        guard accepts(.generator) else { return }
        pendingGenerator = GeneratorRequest(selection: model.detailRevealEpoch)
    }

    func closeGenerator(_ request: GeneratorRequest) {
        if pendingGenerator == request { pendingGenerator = nil }
    }

    func canUse(_ request: GeneratorRequest) -> Bool {
        generator == request && focused(generatorMarker)
    }

    func insert(_ value: String, from request: GeneratorRequest) {
        guard !value.isEmpty, canUse(request) else { return }
        pendingGenerator = nil
        draft.loginPassword = value
    }
}

private extension ItemEditorViewModel {
    var textValues: [String?] {
        [
            name, folderId, notes, expiry, loginUsername, loginPassword, loginTotp,
            cardholderName, cardNumber, cardExpMonth, cardExpYear, cardCode,
            identityTitle, identityFirstName, identityMiddleName, identityLastName,
            identityUsername, identityCompany, identityEmail, identityPhone,
            identityAddress1, identityAddress2, identityAddress3, identityCity,
            identityState, identityPostalCode, identityCountry, identitySsn,
            identityPassportNumber, identityLicenseNumber, sshPrivateKey,
        ]
    }

    func matches(_ initial: ItemEditorViewModel) -> Bool {
        guard cipherType == initial.cipherType, favorite == initial.favorite, reprompt == initial.reprompt,
              textValues.elementsEqual(initial.textValues, by: Self.sameBytes) else { return false }
        let sameUris = loginUris.elementsEqual(initial.loginUris) { left, right in
            left.matchType == right.matchType && left.uri.utf8.elementsEqual(right.uri.utf8)
        }
        guard sameUris else { return false }
        return customFields.elementsEqual(initial.customFields) { left, right in
            left.fieldType == right.fieldType && left.linkedId == right.linkedId
                && left.name.utf8.elementsEqual(right.name.utf8)
                && left.value.utf8.elementsEqual(right.value.utf8)
        }
    }

    nonisolated static func sameBytes(_ left: String?, _ right: String?) -> Bool {
        switch (left, right) {
        case (nil, nil): true
        case let (left?, right?): left.utf8.elementsEqual(right.utf8)
        default: false
        }
    }
}
