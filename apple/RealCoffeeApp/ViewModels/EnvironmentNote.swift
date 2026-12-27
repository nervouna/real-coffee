import Foundation
import Observation
import RealCoffeeKit

@MainActor
enum ItemNotesContent {
    case plain(String)
    case environment(EnvironmentNote)

    static func make(
        for item: FfiVaultItem,
        store: VaultStore,
        model: VaultSplitViewModel,
        retaining previous: EnvironmentNote? = nil
    ) -> Self? {
        guard item.cipherType == .secureNote else {
            previous?.invalidate()
            guard let text = item.notes, !text.isEmpty else { return nil }
            return .plain(text)
        }
        guard store.status == .unlocked,
              let selected = model.selectedItem(in: store), selected == item,
              model.isRevealed(selected, store: store),
              let text = selected.notes, !text.isEmpty else {
            previous?.invalidate()
            return nil
        }
        if let previous, previous.matches(store: store, model: model) {
            return .environment(previous)
        }
        previous?.invalidate()
        let analysis = analyzeDotenv(source: text)
        guard analysis.kind == .complete else { return .plain(text) }
        guard let note = EnvironmentNote(text, analysis: analysis, item: selected, store: store, model: model) else {
            return nil
        }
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

    private let store: VaultStore
    private let model: VaultSplitViewModel
    private let itemID: String
    private let revision: String?
    private let deletedDate: String?
    private let session: UInt64
    private let detail: Int
    private let occurrences: [FfiDotenvOccurrence]
    private let names: [String]
    private let duplicates: Set<String>
    @ObservationIgnored private var source: String?
    private var revealed = Set<UInt64>()
    private var showsSource = false

    fileprivate init?(
        _ source: String,
        analysis: FfiDotenvAnalysis,
        item: FfiVaultItem,
        store: VaultStore,
        model: VaultSplitViewModel
    ) {
        let names = analysis.occurrences.compactMap { source.slice($0.name) }
        guard !names.isEmpty, names.count == analysis.occurrences.count else { return nil }
        self.source = source
        self.store = store
        self.model = model
        self.itemID = item.id
        self.revision = item.revisionDate
        self.deletedDate = item.deletedDate
        self.session = store.sessionEpoch
        self.detail = model.detailRevealEpoch
        self.occurrences = analysis.occurrences
        self.names = names
        let counts = Dictionary(grouping: names, by: { $0 })
        self.duplicates = Set(counts.compactMap { $0.value.count > 1 ? $0.key : nil })

        withObservationTracking {
            _ = store.items
            _ = store.deletedItems
            _ = store.status
            _ = model.detailRevealEpoch
        } onChange: { [weak self] in
            MainActor.assumeIsolated { self?.invalidate() }
        }
    }

    fileprivate func matches(store: VaultStore, model: VaultSplitViewModel) -> Bool {
        self.store === store && self.model === model && currentItem != nil
    }

    private var currentItem: FfiVaultItem? {
        guard let source, store.status == .unlocked, store.sessionEpoch == session,
              model.detailRevealEpoch == detail,
              let item = model.selectedItem(in: store), item.id == itemID,
              item.revisionDate == revision, item.deletedDate == deletedDate,
              item.cipherType == .secureNote, model.isRevealed(item, store: store),
              let text = item.notes, text.utf8.elementsEqual(source.utf8) else { return nil }
        return item
    }

    func invalidate() {
        source = nil
    }

    var rows: [Row] {
        guard !showsSource, let text = currentItem?.notes else { return [] }
        return zip(occurrences, names).map { occurrence, name in
            Row(
                id: occurrence.line,
                name: name,
                isDuplicate: duplicates.contains(name),
                value: revealed.contains(occurrence.line) ? text.slice(occurrence.value) : nil
            )
        }
    }

    var sourceText: String? {
        showsSource ? currentItem?.notes : nil
    }

    @discardableResult
    func toggle(_ line: UInt64) -> Bool {
        guard !showsSource, currentItem != nil, occurrences.contains(where: { $0.line == line }) else {
            return false
        }
        if !revealed.insert(line).inserted {
            revealed.remove(line)
        }
        return true
    }

    @discardableResult
    func toggleSource() -> Bool {
        guard currentItem != nil else { return false }
        revealed.removeAll()
        showsSource.toggle()
        return true
    }

    @discardableResult
    func copy(_ target: Copy) -> Bool {
        guard let item = currentItem, let text = item.notes else { return false }
        let value: String
        switch target {
        case .all:
            value = text
        case .value(let line), .assignment(let line):
            guard !showsSource, let index = occurrences.firstIndex(where: { $0.line == line }) else {
                return false
            }
            let row = occurrences[index]
            if case .value = target {
                guard let literal = text.slice(row.value) else { return false }
                value = literal
            } else {
                guard let token = text.slice(row.valueToken) else { return false }
                value = "\(names[index])=\(token)"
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
