import Foundation
import Testing
@testable import RealCoffeeKit

struct VaultItemSortTests {
    private func item(
        _ id: String,
        name: String,
        modified: String? = nil,
        created: String? = nil
    ) -> FfiVaultItem {
        FfiVaultItem(
            id: id,
            organizationId: nil,
            folderId: nil,
            cipherType: .login,
            name: name,
            notes: nil,
            favorite: false,
            reprompt: nil,
            fields: [],
            login: nil,
            secureNote: nil,
            card: nil,
            identity: nil,
            passwordHistory: [],
            collectionIds: [],
            revisionDate: modified,
            creationDate: created,
            deletedDate: nil
        )
    }

    private func ids(_ items: [FfiVaultItem]) -> [String] {
        items.map(\.id)
    }

    @Test
    func nameAscendingAndDescendingUseLocalizedStandardOrder() {
        let items = [
            item("1", name: "beta"),
            item("2", name: "Alpha"),
            item("3", name: "alpha 2"),
        ]
        #expect(ids(VaultItemSort(key: .name, ascending: true).sorted(items)) == ["2", "3", "1"])
        #expect(ids(VaultItemSort(key: .name, ascending: false).sorted(items)) == ["1", "3", "2"])
    }

    @Test
    func modifiedDescendingPutsNewestFirstAndMissingDateLast() {
        let items = [
            item("none", name: "Aaa"),
            item("old", name: "Bbb", modified: "2024-01-01T00:00:00Z"),
            item("new", name: "Ccc", modified: "2025-01-01T00:00:00Z"),
        ]
        #expect(ids(VaultItemSort(key: .modified, ascending: false).sorted(items)) == ["new", "old", "none"])
    }

    @Test
    func modifiedAscendingStillPutsMissingDateLast() {
        let items = [
            item("none", name: "Aaa"),
            item("old", name: "Bbb", modified: "2024-01-01T00:00:00Z"),
            item("new", name: "Ccc", modified: "2025-01-01T00:00:00Z"),
        ]
        #expect(ids(VaultItemSort(key: .modified, ascending: true).sorted(items)) == ["old", "new", "none"])
    }

    @Test
    func unparsableDateGoesLastInBothDirections() {
        let items = [
            item("bad", name: "Aaa", created: "not a date"),
            item("good", name: "Bbb", created: "2024-01-01T00:00:00Z"),
        ]
        #expect(ids(VaultItemSort(key: .created, ascending: true).sorted(items)) == ["good", "bad"])
        #expect(ids(VaultItemSort(key: .created, ascending: false).sorted(items)) == ["good", "bad"])
    }

    @Test
    func equalCreationDatesKeepNameOrderInBothDirections() {
        let items = [
            item("1", name: "beta", created: "2024-01-01T00:00:00Z"),
            item("2", name: "Alpha", created: "2024-01-01T00:00:00.000Z"),
        ]
        #expect(ids(VaultItemSort(key: .created, ascending: true).sorted(items)) == ["2", "1"])
        #expect(ids(VaultItemSort(key: .created, ascending: false).sorted(items)) == ["2", "1"])
    }

    @Test
    func datesWithAndWithoutFractionalSecondsCompareAsInstants() {
        let items = [
            item("whole", name: "A", modified: "2024-01-01T00:00:00Z"),
            item("fraction", name: "B", modified: "2024-01-01T00:00:00.500Z"),
            item("earlier", name: "C", modified: "2023-12-31T23:59:59.900Z"),
        ]
        #expect(ids(VaultItemSort(key: .modified, ascending: true).sorted(items)) == ["earlier", "whole", "fraction"])
        #expect(ids(VaultItemSort(key: .modified, ascending: false).sorted(items)) == ["fraction", "whole", "earlier"])
    }

    @Test
    func identicalNamesFallBackToItemId() {
        let items = [item("b", name: "Same"), item("a", name: "Same")]
        #expect(ids(VaultItemSort(key: .name, ascending: false).sorted(items)) == ["a", "b"])
    }

    @Test
    func roundTripsThroughJSON() throws {
        let sort = VaultItemSort(key: .created, ascending: false)
        let data = try JSONEncoder().encode(sort)
        #expect(try JSONDecoder().decode(VaultItemSort.self, from: data) == sort)
    }
}
