import Foundation
import RealCoffeeKit
import SwiftUI

@MainActor
struct iOSVaultSelection {
    private let session: UInt64
    private let reveal: Int
    private let environmentFilter: UInt64?
    private let version: VaultStore.ItemVersion?
    private let approval: VaultStore.ItemVersion?

    init(store: VaultStore, model: VaultSplitViewModel) {
        session = store.sessionEpoch
        reveal = model.detailRevealEpoch
        environmentFilter = model.selectedSection == .environments ? model.sidebarSelectionGeneration : nil
        version = model.openVaultItemId.flatMap { store.itemVersion(for: $0) }
        approval = model.openVaultItemId.flatMap { store.repromptVersion(for: $0) }
    }

    func isCurrent(store: VaultStore, model: VaultSplitViewModel) -> Bool {
        guard store.status == .unlocked, store.sessionEpoch == session, model.detailRevealEpoch == reveal else {
            return false
        }
        if model.selectedSection == .environments || environmentFilter != nil {
            guard environmentFilter == model.sidebarSelectionGeneration else { return false }
        }
        guard let id = model.openVaultItemId else { return version == nil }
        guard let version, store.itemVersion(for: id) == version,
              model.selectedItemId?.utf8.elementsEqual(id.utf8) == true else { return false }
        return store.repromptVersion(for: id) == approval
    }
}

@MainActor
final class iOSVariableSearch {
    private var field: (detail: iOSEnvironmentActions, focus: @MainActor () -> Void)?

    func install(_ detail: iOSEnvironmentActions, focus: @escaping @MainActor () -> Void) {
        guard detail.isAvailable else { return }
        field = (detail, focus)
    }

    func remove(_ note: EnvironmentNote) {
        if field?.detail.note === note { field = nil }
    }

    fileprivate func action(store: VaultStore, model: VaultSplitViewModel) -> (@MainActor () -> Void)? {
        guard let field, field.detail.access.store === store, field.detail.access.splitViewModel === model,
              field.detail.isAvailable, let id = model.openVaultItemId,
              id.utf8.elementsEqual(field.detail.access.scope.target.version.itemId.utf8)
        else { return nil }
        return field.focus
    }
}

extension EnvironmentValues {
    @Entry var variableSearch: iOSVariableSearch? = nil
}

@MainActor
struct iOSVaultInput {
    enum Owner { case inactive, modal, textInput, vault }
    enum Command { case paste, find }
    enum Action { case importText, findVariable, searchVault }

    private let store: VaultStore
    private let model: VaultSplitViewModel
    private let compact: Bool
    private let search: iOSVariableSearch
    private let selection: iOSVaultSelection

    init(store: VaultStore, model: VaultSplitViewModel, compact: Bool, search: iOSVariableSearch) {
        self.store = store
        self.model = model
        self.compact = compact
        self.search = search
        selection = iOSVaultSelection(store: store, model: model)
    }

    var isAvailable: Bool {
        selection.isCurrent(store: store, model: model) && model.presentedEditorMode == nil
            && !model.isNewFolderSheetPresented && model.pendingTrash == nil
            && !model.isVerifyingReprompt && model.presentedLargeType(store: store) == nil
    }

    func route(_ command: Command, owner: Owner) -> Action? {
        guard owner == .vault, isAvailable else { return nil }
        switch command {
        case .paste:
            return .importText
        case .find:
            if search.action(store: store, model: model) != nil { return .findVariable }
            return compact && model.openVaultItemId != nil ? nil : .searchVault
        }
    }

    func find(owner: Owner, showVaultSearch: @MainActor () -> Void) {
        switch route(.find, owner: owner) {
        case .findVariable:
            search.action(store: store, model: model)?()
        case .searchVault:
            showVaultSearch()
        default:
            return
        }
    }

    func beginImport() -> iOSEnvironmentImport? {
        guard isAvailable else { return nil }
        return iOSEnvironmentImport(store: store, model: model)
    }

    func paste(owner: Owner, read: @MainActor () -> [NSItemProvider]) -> iOSEnvironmentImport? {
        guard route(.paste, owner: owner) == .importText, let session = beginImport() else { return nil }
        let request = session.request
        session.paste(read(), request: request)
        guard session.isCurrent else {
            session.close()
            return nil
        }
        return session
    }

    func canDrop(_ providers: [NSItemProvider], owner: Owner) -> Bool {
        owner == .vault && isAvailable && iOSEnvironmentImport.dropType(for: providers) != nil
    }

    func drop(_ providers: [NSItemProvider], owner: Owner) -> iOSEnvironmentImport? {
        guard canDrop(providers, owner: owner), let session = beginImport() else { return nil }
        guard session.drop(providers, request: session.request) != nil, session.isCurrent else {
            session.close()
            return nil
        }
        return session
    }
}
