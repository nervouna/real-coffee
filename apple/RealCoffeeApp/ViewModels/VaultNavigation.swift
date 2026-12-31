import AppKit
import Observation
import RealCoffeeKit
import SwiftUI

enum VaultHistoryDirection: String, CaseIterable {
    case back = "["
    case forward = "]"

    var title: String { self == .back ? "Back" : "Forward" }
    var keys: String { "⌘" + rawValue }
    var shortcut: KeyboardShortcut { KeyboardShortcut(KeyEquivalent(Character(rawValue)), modifiers: .command) }
}

@MainActor
@Observable
final class VaultNavigation {
    static let capacity = 50

    @MainActor
    private final class Session {
        weak var store: VaultStore?
        let epoch: UInt64

        init(_ store: VaultStore) {
            self.store = store
            epoch = store.sessionEpoch
        }
    }

    private struct Visit {
        let section: VaultSidebarSection
        let folderID: String?
        let query: String
        let selection: [VaultStore.ItemVersion]
        let scroll: VaultViewport.Position?

        @MainActor
        func available(in store: VaultStore, model: VaultSplitViewModel) -> Bool {
            if let folderID, store.folderChoice(id: folderID) == nil { return false }
            if case .folder(let id) = section, store.folderChoice(id: id) == nil { return false }
            if !selection.isEmpty {
                return model.containsRows(selection, in: store, section: section, folderID: folderID, query: query)
            }
            guard model.hidesEmptyCategories else { return true }
            switch section {
            case .allItems, .watchtower, .folder, .trash:
                return true
            case .favorites, .logins, .apiCredentials, .cards, .identities, .secureNotes, .environments, .sshKeys:
                return store.items.contains {
                    model.matchesSection($0, section: section, store: store, selectedFolderId: folderID)
                }
            }
        }
    }

    private var back: [Visit] = []
    private var forward: [Visit] = []
    private(set) var viewport = VaultViewport()
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var moving = false
    private var session: Session?

    var isBound: Bool { session != nil }

    func isCurrent(in store: VaultStore) -> Bool {
        session?.store === store && session?.epoch == store.sessionEpoch && store.status == .unlocked
    }

    func bind(to store: VaultStore, model: VaultSplitViewModel) {
        guard !isBound, store.status == .unlocked else { return }
        let session = Session(store)
        self.session = session
        observeSession(session, model: model)
    }

    private func observeSession(_ session: Session, model: VaultSplitViewModel) {
        guard let store = session.store else { return }
        let id = store.items.first?.id ?? store.deletedItems.first?.id ?? ""
        withObservationTracking {
            _ = store.status
            _ = store.syncInProgress
            _ = store.itemVersion(for: id)
        } onChange: { [weak self, weak model, weak session] in
            MainActor.assumeIsolated {
                guard let self, let model, let session, self.session === session else { return }
                guard let store = session.store, self.isCurrent(in: store) else {
                    model.clearNavigation()
                    return
                }
                self.viewport.cancel()
                self.observeSession(session, model: model)
            }
        }
    }

    func clear() {
        session = nil
        back.removeAll()
        forward.removeAll()
        revision &+= 1
        replaceViewport()
    }

    func edited(filter: Bool) {
        guard isBound, !moving else { return }
        if !forward.isEmpty { forward.removeAll() }
        if filter {
            replaceViewport()
        } else {
            viewport.cancel()
        }
    }

    func preserveViewport(in store: VaultStore) {
        replaceViewport(VaultViewport(restoring: viewport.position, store: store))
    }

    private func replaceViewport(_ next: VaultViewport = VaultViewport()) {
        viewport.cancel()
        viewport = next
    }

    private func snapshot(_ model: VaultSplitViewModel, in store: VaultStore) -> Visit {
        let selection: [VaultStore.ItemVersion]
        switch model.listSelection {
        case .multiple(let versions):
            selection = versions
        case .single(let id):
            if let id, let version = store.itemVersion(for: id) {
                selection = [version]
            } else {
                selection = []
            }
        }
        let visible = !selection.isEmpty && model.containsRows(selection, in: store)
        return Visit(
            section: model.selectedSection, folderID: model.selectedFolderId, query: model.searchQuery,
            selection: visible ? selection : [], scroll: viewport.position
        )
    }

    func open(
        _ section: VaultSidebarSection, item: VaultStore.ItemVersion? = nil,
        model: VaultSplitViewModel, in store: VaultStore, state: VaultMenuState? = nil
    ) {
        guard isCurrent(in: store) else { return }
        if let item {
            guard store.itemVersion(for: item.itemId) == item,
                  let current = store.publishedItem(for: item.itemId), current.deletedDate == nil else { return }
            model.setDetailsVisible(true, state: state)
        }
        let selection = item.map { [$0] } ?? []
        let source = snapshot(model, in: store)
        if source.section.matchesSelection(section), source.folderID == nil, source.query.isEmpty,
           source.selection == selection, model.listSelection.ids.count == selection.count {
            store.recordUserActivity()
            return
        }
        back.append(source)
        if back.count > Self.capacity { back.removeFirst() }
        forward.removeAll()
        let destination = Visit(
            section: section, folderID: nil, query: "", selection: selection,
            scroll: item.map { VaultViewport.Position(rowID: $0.itemId) }
        )
        apply(destination, model: model, in: store, state: state)
    }

    private func next(
        _ direction: VaultHistoryDirection, model: VaultSplitViewModel, in store: VaultStore
    ) -> (index: Int, visit: Visit)? {
        guard isCurrent(in: store), !store.syncInProgress else { return nil }
        let entries = direction == .back ? back : forward
        guard let index = entries.lastIndex(where: { $0.available(in: store, model: model) }) else { return nil }
        return (index, entries[index])
    }

    func canMove(_ direction: VaultHistoryDirection, model: VaultSplitViewModel, in store: VaultStore) -> Bool {
        next(direction, model: model, in: store) != nil
    }

    fileprivate func move(_ direction: VaultHistoryDirection, from menu: VaultMenuContext) {
        let model = menu.model
        let store = menu.store
        guard let destination = next(direction, model: model, in: store) else { return }
        let current = snapshot(model, in: store)
        switch direction {
        case .back:
            back.removeSubrange(destination.index...)
            forward.append(current)
        case .forward:
            forward.removeSubrange(destination.index...)
            back.append(current)
        }
        apply(destination.visit, model: model, in: store, state: menu.state)
    }

    private func apply(_ visit: Visit, model: VaultSplitViewModel, in store: VaultStore, state: VaultMenuState?) {
        moving = true
        defer { moving = false }
        revision &+= 1
        model.retireNavigationActions(state)
        model.selectedSection = visit.section
        model.selectedFolderId = visit.folderID
        model.searchQuery = visit.query
        model.selectRows(visit.selection, in: store)
        replaceViewport(VaultViewport(restoring: visit.scroll, store: store))
        store.recordUserActivity()
    }
}

extension VaultMenuContext {
    var navigationAvailable: Bool {
        isAvailable && ownsSelection && model.acceptsPresentation(in: store) && model.presentation.handoff == nil
    }

    var sidebarSelection: Binding<VaultSidebarSection> {
        let revision = model.navigation.revision
        return Binding(
            get: { ownsSelection ? model.selectedSection : .allItems },
            set: { section in
                guard revision == model.navigation.revision, !model.selectedSection.matchesSelection(section) else { return }
                go(to: section)
            }
        )
    }

    var searchBinding: Binding<String> {
        let revision = model.navigation.revision
        return Binding(
            get: { ownsSelection && revision == model.navigation.revision ? model.searchQuery : "" },
            set: { query in
                guard ownsSelection, revision == model.navigation.revision else { return }
                model.bindNavigation(to: store)
                model.searchQuery = query
            }
        )
    }

    func watchtowerAction(for id: String) -> @MainActor () -> Void {
        let revision = model.listRevision
        let version = store.itemVersion(for: id)
        return {
            guard navigationAvailable, !store.syncInProgress, revision == model.listRevision,
                  model.selectedSection == .watchtower, model.searchQuery.isEmpty,
                  let version, store.itemVersion(for: id) == version else { return }
            model.navigateToWatchtowerItem(id: id, in: store)
        }
    }

    var historyKeysAvailable: Bool {
        _ = state.focusRevision
        guard ownsSelection, hasFocus() else { return false }
        let responder = state.marker.window?.firstResponder
        guard !(responder is NSText), !(responder is NSTextField) else { return false }
        return VaultCopyFocus.allows(responder)
    }

    func canNavigate(_ direction: VaultHistoryDirection) -> Bool {
        navigationAvailable && historyKeysAvailable && model.navigation.canMove(direction, model: model, in: store)
    }

    func navigate(_ direction: VaultHistoryDirection, event: NSEvent? = nil) {
        guard navigationAvailable, historyKeysAvailable else { return }
        if let event, event.type == .keyDown {
            let window = state.marker.window
            guard !event.isARepeat, window == nil || event.windowNumber == 0 || event.windowNumber == window?.windowNumber
            else { return }
        }
        model.navigation.move(direction, from: self)
    }
}
