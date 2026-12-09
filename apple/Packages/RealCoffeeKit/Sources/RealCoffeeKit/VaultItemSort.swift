import Foundation

public struct VaultItemSort: Codable, Equatable, Sendable {
    public enum Key: String, Codable, CaseIterable, Sendable {
        case mostUsed
        case name
        case modified
        case created

        public var defaultAscending: Bool {
            self == .name
        }
    }

    public var key: Key
    public var ascending: Bool

    public init(key: Key = .mostUsed, ascending: Bool = false) {
        self.key = key
        self.ascending = ascending
    }

    public mutating func select(_ newKey: Key) {
        key = newKey
        ascending = newKey.defaultAscending
    }

    public func sorted(_ items: [FfiVaultItem], usageCounts: [String: Int]) -> [FfiVaultItem] {
        switch key {
        case .mostUsed:
            return items.sorted { lhs, rhs in
                let left = usageCounts[lhs.id] ?? 0
                let right = usageCounts[rhs.id] ?? 0
                if left != right {
                    return ascending ? left < right : left > right
                }
                return Self.nameThenId(lhs, rhs)
            }
        case .name:
            return items.sorted { lhs, rhs in
                let order = Self.compareNames(lhs, rhs)
                if order != .orderedSame {
                    return ascending ? order == .orderedAscending : order == .orderedDescending
                }
                return lhs.id < rhs.id
            }
        case .modified:
            return sortedByDate(items) { $0.revisionDate }
        case .created:
            return sortedByDate(items) { $0.creationDate }
        }
    }

    private func sortedByDate(
        _ items: [FfiVaultItem],
        date: (FfiVaultItem) -> String?
    ) -> [FfiVaultItem] {
        let keyed = items.map { (item: $0, instant: date($0).flatMap(vaultDateInstant)) }
        return keyed.sorted { lhs, rhs in
            switch (lhs.instant, rhs.instant) {
            case (nil, .some):
                return false
            case (.some, nil):
                return true
            case (.some(let left), .some(let right)) where left != right:
                return ascending ? left < right : left > right
            default:
                return Self.nameThenId(lhs.item, rhs.item)
            }
        }.map(\.item)
    }

    private static func compareNames(_ lhs: FfiVaultItem, _ rhs: FfiVaultItem) -> ComparisonResult {
        lhs.name.localizedStandardCompare(rhs.name)
    }

    private static func nameThenId(_ lhs: FfiVaultItem, _ rhs: FfiVaultItem) -> Bool {
        let order = compareNames(lhs, rhs)
        if order != .orderedSame {
            return order == .orderedAscending
        }
        return lhs.id < rhs.id
    }
}
