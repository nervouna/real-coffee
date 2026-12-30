import Foundation
import Observation
import RealCoffeeKit

@MainActor
enum ItemNotesContent {
    case plain(String)
    case environment(EnvironmentNote)

    static func make(
        for access: VaultDetailAccess?,
        store: VaultStore,
        model: VaultSplitViewModel,
        retaining previous: EnvironmentNote? = nil
    ) -> Self? {
        guard let access, access.belongs(to: model), access.canReadFields,
              store.itemVersion(for: access.target.version.itemId) == access.target.version,
              let item = store.publishedItem(for: access.target.version.itemId),
              let text = item.notes, !text.isEmpty else {
            previous?.invalidate()
            return nil
        }
        if let previous, previous.matches(access, model: model) {
            return .environment(previous)
        }
        defer { previous?.invalidate() }
        guard item.cipherType == .secureNote else { return .plain(text) }
        let analysis = analyzeDotenv(source: text)
        guard analysis.kind == .complete else { return .plain(text) }
        guard let note = EnvironmentNote(text, analysis: analysis, access: access, store: store, model: model) else {
            return nil
        }
        #if os(macOS)
        note.takePendingExport(from: previous)
        #endif
        return .environment(note)
    }
}

@MainActor
@Observable
final class EnvironmentNote {
    enum Copy: Equatable {
        case value(UInt64)
        case assignment(UInt64)
        case all
    }

    struct Row: Identifiable {
        let id: UInt64
        let name: String
        let isDuplicate: Bool
        let value: String?

        var displayValue: String {
            guard let value else { return "••••••••••••" }
            return value.isEmpty ? "Empty value" : value
        }

        var accessibilityValue: String {
            value == nil ? "Hidden value" : displayValue
        }
    }

    @ObservationIgnored private weak var store: VaultStore?
    @ObservationIgnored private weak var model: VaultSplitViewModel?
    @ObservationIgnored private var access: VaultDetailAccess?
    #if os(macOS)
    @ObservationIgnored private(set) var exportState = EnvironmentExport.State()
    #endif
    private let revealSession: UUID
    private let occurrences: [FfiDotenvOccurrence]
    private let duplicateLines: Set<UInt64>
    private var revealed = Set<UInt64>()
    private var showsSource = false

    fileprivate init?(
        _ source: String,
        analysis: FfiDotenvAnalysis,
        access: VaultDetailAccess,
        store: VaultStore,
        model: VaultSplitViewModel
    ) {
        guard !analysis.occurrences.isEmpty else { return nil }
        var seen: [String: UInt64] = [:]
        var duplicates = Set<UInt64>()
        for occurrence in analysis.occurrences {
            guard let name = source.slice(occurrence.name) else { return nil }
            if let earlier = seen.updateValue(occurrence.line, forKey: name) {
                duplicates.insert(earlier)
                duplicates.insert(occurrence.line)
            }
        }
        self.access = access
        self.store = store
        self.model = model
        self.revealSession = model.inlineRevealSession
        self.occurrences = analysis.occurrences
        self.duplicateLines = duplicates
    }

    func matches(_ candidate: VaultDetailAccess, model: VaultSplitViewModel) -> Bool {
        self.model === model && access?.target == candidate.target && revealSession == model.inlineRevealSession
    }

    private var currentItem: FfiVaultItem? {
        guard let access, revealSession == model?.inlineRevealSession, access.canReadFields else { return nil }
        return store?.publishedItem(for: access.target.version.itemId)
    }

    func invalidate() {
        access = nil
        #if os(macOS)
        exportState.request?.cancel()
        #endif
    }

    #if os(macOS)
    fileprivate func takePendingExport(from previous: EnvironmentNote?) {
        guard let previous, let model, previous.model === model, previous.access?.target == access?.target,
              let request = previous.exportState.request, request === model.presentation.environmentExport,
              request.isAuthorized else { return }
        exportState = previous.exportState
        previous.exportState = EnvironmentExport.State()
    }

    var canExport: Bool {
        guard let item = currentItem, let model, model.presentedEditorMode == nil,
              store?.keyHandoffAccount != nil else { return false }
        return item.cipherType == .secureNote && item.deletedDate == nil && item.notes != nil
    }

    func beginExport() -> EnvironmentExport? {
        guard canExport, let access, let model, let store, let account = store.keyHandoffAccount else { return nil }
        let sidebar = model.sidebarSelectionGeneration
        let editor = model.editorGeneration
        let request = EnvironmentExport { [weak model, weak store] in
            guard let model, let store, access.canReadFields, model.sidebarSelectionGeneration == sidebar,
                  model.editorGeneration == editor, model.presentedEditorMode == nil, store.keyHandoffAccount == account,
                  let item = store.publishedItem(for: access.target.version.itemId),
                  item.cipherType == .secureNote, item.deletedDate == nil,
                  let text = item.notes, analyzeDotenv(source: text).kind == .complete else { return nil }
            return text
        }
        model.presentation.environmentExport?.cancel()
        model.presentation.environmentExport = request
        exportState.request = request
        return request
    }
    #endif

    var rows: [Row] {
        guard !showsSource, let text = currentItem?.notes else { return [] }
        return occurrences.compactMap { occurrence in
            guard let name = text.slice(occurrence.name) else { return nil }
            return Row(
                id: occurrence.line,
                name: name,
                isDuplicate: duplicateLines.contains(occurrence.line),
                value: revealed.contains(occurrence.line) ? text.slice(occurrence.value) : nil
            )
        }
    }

    var sourceText: String? {
        showsSource ? currentItem?.notes : nil
    }

    @discardableResult
    func toggle(_ line: UInt64, ifRevealed expected: Bool? = nil) -> Bool {
        guard !showsSource, access?.canToggleInline == true, currentItem != nil,
              occurrences.contains(where: { $0.line == line }) else {
            return false
        }
        if let expected, revealed.contains(line) != expected { return false }
        if !revealed.insert(line).inserted {
            revealed.remove(line)
        }
        return true
    }

    @discardableResult
    func toggleSource() -> Bool {
        guard access?.canToggleInline == true, currentItem != nil else { return false }
        revealed.removeAll()
        showsSource.toggle()
        return true
    }

    @discardableResult
    func copy(_ target: Copy) -> Bool {
        guard let store, let model, let item = currentItem, let text = item.notes else { return false }
        let value: String
        switch target {
        case .all:
            value = text
        case .value(let line), .assignment(let line):
            guard !showsSource, let row = occurrences.first(where: { $0.line == line }) else {
                return false
            }
            if case .value = target {
                guard let literal = text.slice(row.value) else { return false }
                value = literal
            } else {
                guard let name = text.slice(row.name), let token = text.slice(row.valueToken) else { return false }
                value = "\(name)=\(token)"
            }
        }
        return model.copySecret(value, of: item, store: store)
    }
}

private extension String {
    func slice(_ range: FfiUtf8Range) -> String? {
        let bytes = utf8
        guard let start = Int(exactly: range.start), let end = Int(exactly: range.endExclusive),
              start <= end, end <= bytes.count else { return nil }
        let lower = bytes.index(bytes.startIndex, offsetBy: start)
        let upper = bytes.index(lower, offsetBy: end - start)
        let slice = bytes[lower..<upper]
        let text = String(decoding: slice, as: UTF8.self)
        return text.utf8.elementsEqual(slice) ? text : nil
    }
}
