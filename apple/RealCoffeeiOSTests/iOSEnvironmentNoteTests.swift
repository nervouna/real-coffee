import Foundation
import RealCoffeeKit
import Testing
import UniformTypeIdentifiers
@testable import RealCoffeeiOS

@Suite
@MainActor
struct iOSEnvironmentNoteTests {
    private let literal = "茶 ${HOST}\\\"\r\n# inside"
    private var source: String {
        "\u{FEFF}# heading\r\nexport MODE = \"\(literal)\" # tail\r\nEMPTY=\r\nMODE='second=2'"
    }

    private func open(in harness: iOSTestStoreHarness) async throws -> iOSEnvironmentActions {
        let item = iOSTestFixtures.secureNote(id: "config", name: "Example", notes: source)
        harness.engine.storedItems = [item, iOSTestFixtures.login(id: "other", name: "Other")]
        let store = harness.store
        _ = try await store.signIn(
            baseUrl: "https://vault.example", email: "test@example.invalid", masterPassword: UUID().uuidString
        )
        let model = VaultSplitViewModel()
        model.openVaultItemId = item.id
        model.openItemDetail(id: item.id)
        let detail = iOSDetailAccess(store: store, splitViewModel: model, item: item, showsVaultItem: true)
        let access = try #require(detail)
        guard case .environment(let note) = access.notesContent() else {
            throw POSIXError(.EINVAL)
        }
        return iOSEnvironmentActions(note: note, access: access, clipboardBanner: ClipboardBannerController())
    }

    private func perform(
        _ action: iOSDetailRowMenu.Action,
        on row: EnvironmentNote.Row,
        in detail: iOSEnvironmentActions
    ) {
        let menu = iOSDetailRowMenu(variableIsRevealed: row.value != nil)
        detail.handlers(for: row).perform(action, menu: menu, access: detail.access.scope) { _ in
            Issue.record("A variable action must not open a URL")
        }
    }

    @Test
    func findingAKeyKeepsLineIdentityMasksAndIndependentReveals() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(in: harness)
        detail.access.splitViewModel.searchQuery = "Example"
        let count = harness.pasteboard.changeCount
        let rows = detail.rows()
        #expect(rows.map(\.name) == ["MODE", "EMPTY", "MODE"])
        #expect(rows.map(\.id) == [2, 4, 5])
        #expect(rows.map(\.isDuplicate) == [true, false, true])
        #expect(rows.allSatisfy { $0.value == nil && $0.accessibilityValue == "Hidden value" })
        #expect(Set(rows.map(\.displayValue)).count == 1)
        let filtered = detail.rows(matching: "od")
        #expect(filtered.map(\.id) == [2, 5])
        for query in ["second", "inside", "HOST", "heading", "tail", "MODE="] {
            #expect(detail.rows(matching: query).isEmpty)
        }
        let last = try #require(filtered.last)
        let pending = detail.handlers(for: last)
        perform(.reveal, on: last, in: detail)
        pending.toggleReveal?()
        let revealed = detail.rows().map(\.value) == [nil, nil, "second=2"]
        #expect(revealed)
        #expect(detail.rows(matching: "second").isEmpty)
        let empty = try #require(detail.rows(matching: "empty").first)
        perform(.reveal, on: empty, in: detail)
        let visibleEmpty = detail.rows(matching: "empty").first?.accessibilityValue == "Empty value"
        #expect(visibleEmpty)
        harness.engine.storedItems[1].name = "Updated"
        harness.engine.storedItems.reverse()
        try harness.store.reloadItemsFromSharedStorage()
        guard case .environment(let reused) = detail.access.notesContent(retaining: detail.note) else {
            Issue.record("Expected an unrelated change to keep the current note")
            return
        }
        #expect(reused === detail.note)
        let visibleLast = try #require(detail.rows(matching: "MODE").last)
        let staleHide = detail.handlers(for: visibleLast)
        perform(.hide, on: visibleLast, in: detail)
        staleHide.toggleReveal?()
        let emptyOnly = detail.rows().map(\.value) == [nil, "", nil]
        #expect(emptyOnly)
        #expect(detail.access.splitViewModel.searchQuery == "Example")
        #expect(!detail.clipboardBanner.isVisible)
        #expect(harness.pasteboard.changeCount == count)
    }

    @Test
    func rowAndMenuCopyUseOneConcealedWriteAndLiteralUTF8Spans() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(in: harness)
        let banner = detail.clipboardBanner
        let mode = detail.rows(matching: "MODE")
        let first = try #require(mode.first)
        let last = try #require(mode.last)
        let empty = try #require(detail.rows(matching: "EMPTY").first)
        func check(_ expected: String, label: String) {
            let expectedBytes = Data(expected.utf8)
            let bytes = harness.pasteboard.data(forPasteboardType: UTType.utf8PlainText.identifier)
            let exactBytes = bytes == expectedBytes
            #expect(exactBytes)
            let exact = bytes.map { String(decoding: $0, as: UTF8.self).utf8.elementsEqual(expected.utf8) } == true
            #expect(exact)
            let reference = NSString(data: expectedBytes, encoding: String.Encoding.utf8.rawValue) as String?
            let text = harness.pasteboard.string
            let exactText = if let reference, let text {
                text.utf8.elementsEqual(reference.utf8)
            } else {
                false
            }
            #expect(exactText)
            #expect(banner.copiedLabel == label)
            #expect(banner.isVisible)
            #expect(detail.rows().allSatisfy { $0.value == nil })
        }
        perform(.copyValue, on: first, in: detail)
        check(literal, label: "Value")
        #expect(harness.store.frecency["config"]?.useCount == 1)
        perform(.copyAssignment, on: first, in: detail)
        check("MODE=\"\(literal)\"", label: "Assignment")
        perform(.copyValue, on: empty, in: detail)
        check("", label: "Value")
        perform(.copyAssignment, on: empty, in: detail)
        check("EMPTY=", label: "Assignment")
        perform(.copyValue, on: last, in: detail)
        check("second=2", label: "Value")
        perform(.copyAssignment, on: last, in: detail)
        check("MODE='second=2'", label: "Assignment")
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        #expect(detail.copy(.all, now: now))
        check(source, label: "Configuration")
        #expect(banner.remainingSeconds(at: now.addingTimeInterval(10)) == 20)
        #expect(!detail.copy(.value(3)))
        #expect(harness.store.frecency["config"]?.useCount == 7)
        banner.clearClipboardNow(store: harness.store)
        #expect(!banner.isVisible)
        #expect(harness.pasteboard.string == nil)
    }

    @Test
    func variableCopyExpiresWithTheBannerAndDismissedNotesCannotActAgain() async throws {
        let harness = iOSTestStoreHarness.make()
        defer { harness.cleanup() }
        let detail = try await open(in: harness)
        harness.store.clipboardClearTimeoutSeconds = 0.25
        #expect(detail.copy(.assignment(5)))
        let deadline = ContinuousClock.now + .seconds(5)
        while detail.clipboardBanner.isVisible || harness.pasteboard.string != nil {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(15))
        }
        let retained = try #require(detail.rows().last)
        detail.note.invalidate()
        #expect(!detail.isAvailable)
        perform(.reveal, on: retained, in: detail)
        perform(.copyAssignment, on: retained, in: detail)
        #expect(detail.rows().isEmpty)
        #expect(!detail.copy(.all))
        #expect(harness.pasteboard.string == nil)
        #expect(!detail.clipboardBanner.isVisible)
    }

    @Test
    func anotherAuthorizedDetailCannotUseOccurrencesFromTheFirstStore() async throws {
        let first = iOSTestStoreHarness.make()
        defer { first.cleanup() }
        let second = iOSTestStoreHarness.make()
        defer { second.cleanup() }
        let old = try await open(in: first)
        let current = try await open(in: second)
        let mismatched = iOSEnvironmentActions(
            note: old.note, access: current.access, clipboardBanner: current.clipboardBanner
        )
        #expect(!mismatched.isAvailable)
        #expect(mismatched.rows().isEmpty)
        #expect(!mismatched.copy(.all))
        let row = try #require(old.rows().first)
        perform(.copyValue, on: row, in: mismatched)
        perform(.reveal, on: row, in: mismatched)
        let menu = iOSDetailRowMenu(variableIsRevealed: false)
        let retained = old.handlers(for: row)
        for action in menu.actions {
            retained.perform(action, menu: menu, access: current.access.scope) { _ in
                Issue.record("Unexpected URL")
            }
        }
        #expect(old.rows().allSatisfy { $0.value == nil })
        #expect(first.pasteboard.string == nil)
        #expect(second.pasteboard.string == nil)
        #expect(!old.clipboardBanner.isVisible)
        #expect(!current.clipboardBanner.isVisible)
    }
}
