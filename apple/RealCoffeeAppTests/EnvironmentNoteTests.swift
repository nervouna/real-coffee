import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
import Vision
@testable import RealCoffee

@Suite
@MainActor
struct EnvironmentNoteTests {
    @MainActor
    private final class Fixture {
        let harness = TestStoreHarness.make()
        let model = VaultSplitViewModel()
        let password = UUID().uuidString
        let original: FfiVaultItem

        var store: VaultStore { harness.store }
        var board: NSPasteboard { harness.pasteboard }

        init(_ text: String, protected: Bool = false) async throws {
            var item = TestFixtures.secureNote(id: "sample", name: "Fixture", notes: text)
            if protected { item.reprompt = 1 }
            original = item
            try await signIn()
            model.selectedItemId = item.id
        }

        func signIn() async throws {
            harness.engine.storedItems = [original]
            _ = try await store.signIn(
                baseUrl: "https://vault.example",
                email: "fixture@example.com",
                masterPassword: password
            )
        }

        func verify() async throws {
            let item = try #require(model.selectedItem(in: store))
            model.repromptPassword = password
            let accepted = await model.submitRepromptPassword(for: item, store: store)
            try #require(accepted)
        }

        func open(retaining previous: EnvironmentNote? = nil) -> EnvironmentNote? {
            let access = VaultDetailAccess(store: store, model: model, id: original.id)
            let content = ItemNotesContent.make(for: access, store: store, model: model, retaining: previous)
            guard case .environment(let note) = content else { return nil }
            return note
        }

        func checkCopy(_ action: EnvironmentNote.Copy, in note: EnvironmentNote, expected: String) {
            let count = board.changeCount
            #expect(note.copy(action))
            #expect(board.changeCount != count)
            #expect(board.types?.contains(.concealed) == true)
            let expectedBytes = Data(expected.utf8)
            let bytes = board.data(forType: .string)
            let exactBytes = bytes == expectedBytes
            #expect(exactBytes, "[environment:bytes]")
            let exact = bytes.map { String(decoding: $0, as: UTF8.self).utf8.elementsEqual(expected.utf8) } == true
            #expect(exact, "[environment:decode]")
            let reference = NSString(data: expectedBytes, encoding: String.Encoding.utf8.rawValue) as String?
            let text = board.string(forType: .string)
            let exactText = if let reference, let text {
                text.utf8.elementsEqual(reference.utf8)
            } else {
                false
            }
            #expect(exactText, "[environment:text]")
        }
    }

    @Test
    func orderedOccurrencesKeepExactCopyFormsWithoutRevealing() async throws {
        let literal = "\u{FEFF}茶 ${HOST}\\\"\r\n# inside"
        let source = "\u{FEFF}# header\r\nexport MODE = \"\(literal)\" # tail\r\nEMPTY=\r\nMODE='two=2'"
        let fixture = try await Fixture(source)
        defer { fixture.harness.cleanup() }
        let note = try #require(fixture.open())
        let rows = note.rows
        #expect(rows.map(\.name) == ["MODE", "EMPTY", "MODE"])
        #expect(rows.map(\.id) == [2, 4, 5])
        #expect(rows.map(\.isDuplicate) == [true, false, true])
        #expect(rows.allSatisfy { $0.value == nil })
        #expect(Set(rows.map(\.displayValue)).count == 1)
        #expect(rows.allSatisfy { $0.accessibilityValue == "Hidden value" })
        let sourceHidden = note.sourceText == nil
        #expect(sourceHidden)
        fixture.checkCopy(.value(2), in: note, expected: literal)
        fixture.checkCopy(.assignment(2), in: note, expected: "MODE=\"\(literal)\"")
        fixture.checkCopy(.value(4), in: note, expected: "")
        fixture.checkCopy(.assignment(4), in: note, expected: "EMPTY=")
        fixture.checkCopy(.value(5), in: note, expected: "two=2")
        fixture.checkCopy(.assignment(5), in: note, expected: "MODE='two=2'")
        fixture.checkCopy(.all, in: note, expected: source)
        #expect(note.rows.allSatisfy { $0.value == nil })
        #expect(!note.copy(.value(3)))
    }

    @Test
    func independentRevealsAndSourceNeverCopyAndReturningMasksAll() async throws {
        let source = "A=first\nA=second\nEMPTY=\n"
        let fixture = try await Fixture(source)
        defer { fixture.harness.cleanup() }
        let count = fixture.board.changeCount
        let note = try #require(fixture.open())
        #expect(note.toggle(2))
        let secondOnly = note.rows.map(\.value) == [nil, "second", nil]
        #expect(secondOnly)
        #expect(note.toggle(1))
        #expect(note.toggle(2))
        #expect(note.toggle(3))
        let firstAndEmpty = note.rows.map(\.value) == ["first", nil, ""]
        #expect(firstAndEmpty)
        #expect(note.toggleSource())
        let exact = note.sourceText?.utf8.elementsEqual(source.utf8) == true
        #expect(exact)
        #expect(note.rows.isEmpty)
        #expect(!note.copy(.assignment(1)))
        #expect(note.toggleSource())
        let sourceHidden = note.sourceText == nil
        #expect(sourceHidden)
        #expect(note.rows.count == 3)
        #expect(note.rows.allSatisfy { $0.value == nil })
        #expect(fixture.board.changeCount == count)
    }

    @Test
    func originalNotesStayPlainOutsideCompleteSecureNotes() async throws {
        let fixture = try await Fixture("A line of prose")
        defer { fixture.harness.cleanup() }
        let login = TestFixtures.login(id: "login", name: "Example", notes: "EXAMPLE=value")
        fixture.harness.engine.storedItems.append(login)
        _ = try await fixture.store.sync()
        for item in [fixture.original, login] {
            fixture.model.selectedItemId = item.id
            let access = try #require(VaultDetailAccess(store: fixture.store, model: fixture.model, item: item))
            let content = ItemNotesContent.make(for: access, store: fixture.store, model: fixture.model)
            guard case .plain(let text) = content else {
                Issue.record("Expected the ordinary Notes section")
                continue
            }
            let untouched = text == item.notes
            #expect(untouched)
        }
    }

    @Test
    func unrelatedRefreshAndReorderingKeepTheSameIndependentDisclosures() async throws {
        let fixture = try await Fixture("FIRST=one\nSECOND=two", protected: true)
        defer { fixture.harness.cleanup() }
        try await fixture.verify()
        let rows = try #require(fixture.open())
        let source = try #require(fixture.open())
        #expect(rows.toggle(2))
        #expect(source.toggleSource())
        let before = fixture.board.changeCount
        var other = TestFixtures.secureNote(id: "other", name: "Other", notes: "THIRD=three")
        fixture.harness.engine.storedItems.append(other)
        _ = try await fixture.store.sync()
        _ = try await fixture.store.sync()
        other.notes = "FOURTH=four"
        fixture.harness.engine.storedItems = [other, fixture.original]
        try fixture.store.reloadItemsFromSharedStorage()
        #expect(fixture.open(retaining: rows) === rows)
        #expect(fixture.open(retaining: source) === source)
        let unchanged = rows.rows.map(\.value) == [nil, "two"] && source.sourceText == fixture.original.notes
        #expect(unchanged)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(fixture.board.changeCount == before)
        fixture.checkCopy(.assignment(2), in: rows, expected: "SECOND=two")
    }

    @Test(arguments: [false, true])
    func metadataRetainsApprovalButInvalidatesEveryPreviousAction(_ folderChange: Bool) async throws {
        let fixture = try await Fixture("FIRST=one", protected: true)
        defer { fixture.harness.cleanup() }
        try await fixture.verify()
        let rows = try #require(fixture.open())
        let source = try #require(fixture.open())
        #expect(rows.toggle(1))
        #expect(source.toggleSource())
        let before = fixture.board.changeCount
        var changed = fixture.original
        if folderChange {
            changed.folderId = "other-folder"
        } else {
            changed.favorite.toggle()
        }
        changed.revisionDate = "2026-12-27T00:00:01Z"
        fixture.harness.engine.storedItems = [changed]
        _ = try await fixture.store.sync()
        let dismissed = rows.rows.isEmpty && source.sourceText == nil
        #expect(dismissed)
        #expect(!rows.toggle(1))
        #expect(!rows.copy(.value(1)))
        #expect(!rows.copy(.assignment(1)))
        #expect(!source.toggleSource())
        #expect(!source.copy(.all))
        let fresh = try #require(fixture.open(retaining: rows))
        #expect(fresh !== rows)
        let masked = fresh.rows.count == 1 && fresh.rows.first?.value == nil && fresh.sourceText == nil
        #expect(masked)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 1)
        #expect(fixture.board.changeCount == before)
        fixture.checkCopy(.value(1), in: fresh, expected: "one")
    }

    @Test
    func repeatedReplacementAndReverificationCannotReviveEitherPriorTarget() async throws {
        let fixture = try await Fixture("KEY=é", protected: true)
        defer { fixture.harness.cleanup() }
        try await fixture.verify()
        let first = try #require(fixture.open())
        let firstAccess = try #require(VaultDetailAccess(store: fixture.store, model: fixture.model, item: fixture.original))
        #expect(first.toggle(1))
        let before = fixture.board.changeCount
        var changed = fixture.original
        changed.favorite.toggle()
        changed.notes = "KEY=e\u{301}"
        fixture.harness.engine.storedItems = [changed]
        try fixture.store.reloadItemsFromSharedStorage()
        #expect(fixture.open() == nil)
        try await fixture.verify()
        let second = try #require(fixture.open())
        #expect(second.toggleSource())
        #expect(!first.copy(.value(1)))
        fixture.harness.engine.storedItems = [fixture.original]
        _ = try await fixture.store.sync()
        #expect(fixture.open() == nil)
        try await fixture.verify()
        let current = try #require(fixture.open())
        let staleRejected = ItemNotesContent.make(for: firstAccess, store: fixture.store, model: fixture.model) == nil
        #expect(staleRejected)
        for previous in [first, second] {
            let hidden = previous.rows.isEmpty && previous.sourceText == nil
            #expect(hidden)
            #expect(!previous.toggle(1))
            #expect(!previous.toggleSource())
            #expect(!previous.copy(.all))
            #expect(!previous.copy(.assignment(1)))
        }
        let masked = current.rows.count == 1 && current.rows.first?.value == nil && current.sourceText == nil
        #expect(masked)
        #expect(fixture.harness.engine.verifyMasterPasswordCallCount == 3)
        #expect(fixture.board.changeCount == before)
        fixture.checkCopy(.assignment(1), in: current, expected: "KEY=é")
    }

    @Test
    func protectedSourceCannotBorrowAnEqualEpochFromAnotherStoreOrModel() async throws {
        let first = try await Fixture("K=example", protected: true)
        defer { first.harness.cleanup() }
        let second = try await Fixture("K=example", protected: true)
        defer { second.harness.cleanup() }
        try await first.verify()
        let old = try #require(first.open())
        #expect(old.toggleSource())
        let firstAccess = try #require(VaultDetailAccess(store: first.store, model: first.model, item: first.original))
        let refusedStore = ItemNotesContent.make(for: firstAccess, store: second.store, model: first.model) == nil
        let refusedModel = ItemNotesContent.make(for: firstAccess, store: first.store, model: second.model) == nil
        #expect(refusedStore)
        #expect(refusedModel)
        let secondAccess = try #require(VaultDetailAccess(store: second.store, model: first.model, item: second.original))
        #expect(!secondAccess.canReadFields)
        let hidden = old.sourceText == nil
        #expect(hidden)
        #expect(!old.copy(.all))
        #expect(first.open() == nil)
        try await first.verify()
        #expect(!old.toggleSource())
        #expect(!old.copy(.all))
    }

    enum Change: CaseIterable, Equatable, Sendable {
        case lock, signOut, selection, reprompt, revision, replacement, removal, trash
    }

    @Test(arguments: Change.allCases)
    func previousActionsStayRevokedAfterReturningToTheSameNote(_ change: Change) async throws {
        let fixture = try await Fixture("NAME=original", protected: true)
        defer { fixture.harness.cleanup() }
        #expect(fixture.open() == nil)
        try await fixture.verify()
        let note = try #require(fixture.open())
        let sourceNote = try #require(fixture.open())
        let pendingCopy = { note.copy(.value(1)) }
        let pendingReveal = { note.toggle(1) }
        #expect(note.toggle(1))
        #expect(sourceNote.toggleSource())
        let showingSource = sourceNote.sourceText != nil
        #expect(showingSource)
        switch change {
        case .lock:
            try await fixture.store.lock()
            let hidden = sourceNote.sourceText == nil
            #expect(hidden)
            try await fixture.store.unlockWithPassword(fixture.password)
        case .signOut:
            try await fixture.store.signOut()
            let hidden = sourceNote.sourceText == nil
            #expect(hidden)
            try await fixture.signIn()
        case .selection:
            fixture.model.selectedItemId = nil
            fixture.model.selectedItemId = fixture.original.id
        case .reprompt:
            fixture.model.endDetailReveal()
            #expect(fixture.open() == nil)
        case .removal:
            fixture.harness.engine.storedItems = []
            try fixture.store.reloadItemsFromSharedStorage()
            let hidden = note.rows.isEmpty && sourceNote.sourceText == nil
            #expect(hidden)
            fixture.harness.engine.storedItems = [fixture.original]
            try fixture.store.reloadItemsFromSharedStorage()
            #expect(fixture.open() == nil)
        case .revision, .replacement, .trash:
            var changed = fixture.original
            if change == .revision {
                changed.revisionDate = "2026-12-20T00:00:00Z"
            } else if change == .replacement {
                changed.notes = "NEW_NAME=changed"
            } else {
                changed.deletedDate = "2026-12-20T00:00:00Z"
            }
            fixture.harness.engine.storedItems = [changed]
            _ = try await fixture.store.sync()
            let hidden = sourceNote.sourceText == nil
            #expect(hidden)
            if change == .replacement {
                try await fixture.verify()
                let updated = try #require(fixture.open(retaining: note))
                #expect(updated.rows.map(\.name) == ["NEW_NAME"])
                #expect(updated.rows.allSatisfy { $0.value == nil })
            }
            fixture.harness.engine.storedItems = [fixture.original]
            _ = try await fixture.store.sync()
        }
        try await fixture.verify()
        let baseline = fixture.board.changeCount
        #expect(!pendingCopy())
        #expect(!pendingReveal())
        #expect(!sourceNote.copy(.all))
        #expect(!note.toggleSource())
        let hidden = sourceNote.sourceText == nil && note.rows.isEmpty
        #expect(hidden)
        #expect(fixture.board.changeCount == baseline)
        let reopened = try #require(fixture.open(retaining: note))
        #expect(reopened !== note)
        #expect(reopened.rows.count == 1)
        #expect(reopened.rows.allSatisfy { $0.value == nil })
        let reopenedMasked = reopened.sourceText == nil
        #expect(reopenedMasked)
    }

    @Test
    func canonicallyEquivalentReplacementRequiresFreshByteRanges() async throws {
        let fixture = try await Fixture("FIRST=é\nSECOND=end")
        defer { fixture.harness.cleanup() }
        let old = try #require(fixture.open())
        #expect(old.toggle(1))
        var changed = fixture.original
        changed.notes = "FIRST=e\u{301}\nSECOND=end"
        fixture.harness.engine.storedItems = [changed]
        _ = try await fixture.store.sync()
        let count = fixture.board.changeCount
        #expect(!old.copy(.value(2)))
        #expect(!old.toggleSource())
        let oldRowsHidden = old.rows.isEmpty
        #expect(oldRowsHidden)
        #expect(fixture.board.changeCount == count)
        let fresh = try #require(fixture.open(retaining: old))
        #expect(fresh !== old)
        #expect(fresh.rows.allSatisfy { $0.value == nil })
        fixture.checkCopy(.value(1), in: fresh, expected: "e\u{301}")
        fixture.checkCopy(.assignment(2), in: fresh, expected: "SECOND=end")
    }

    @Test
    func anotherStoreWithTheSameItemCannotReuseARevealedPresentation() async throws {
        let first = try await Fixture("A=example")
        defer { first.harness.cleanup() }
        let second = try await Fixture("A=example")
        defer { second.harness.cleanup() }
        let previously = try #require(first.open())
        #expect(previously.toggle(1))
        let fresh = try #require(second.open(retaining: previously))
        #expect(fresh !== previously)
        #expect(fresh.rows.first?.value == nil)
        #expect(!previously.copy(.all))
    }

    @Test
    func hidingTheDetailInvalidatesRevealedRowsAndTheirCallbacks() async throws {
        let fixture = try await Fixture("A=example")
        defer { fixture.harness.cleanup() }
        let note = try #require(fixture.open())
        #expect(note.toggle(1))
        #expect(note.rows.first?.value != nil)
        note.invalidate()
        #expect(note.rows.isEmpty)
        #expect(!note.copy(.assignment(1)))
        #expect(!note.toggle(1))
        let reopened = try #require(fixture.open(retaining: note))
        #expect(reopened.rows.count == 1)
        #expect(reopened.rows.first?.value == nil)
    }

    @Test
    func copyingUsesTheExistingConcealedClipboardTimeout() async throws {
        let fixture = try await Fixture("A=example")
        defer { fixture.harness.cleanup() }
        fixture.store.clipboardClearTimeoutSeconds = 0.25
        let note = try #require(fixture.open())
        fixture.checkCopy(.value(1), in: note, expected: "example")
        let deadline = ContinuousClock.now + .seconds(5)
        while fixture.board.string(forType: .string) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((fixture.board.types ?? []).isEmpty)
    }

    private func accessibleElements(in host: NSView) -> [any NSAccessibilityProtocol] {
        var elements = [any NSAccessibilityProtocol]()
        var visited = Set<ObjectIdentifier>()
        var pending: [Any] = [host]
        while let node = pending.popLast() {
            guard let element = node as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { continue }
            elements.append(element)
            if let view = element as? NSView {
                for subview in view.subviews {
                    pending.append(subview)
                }
            }
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
            if let children = element.accessibilityChildrenInNavigationOrder() as NSArray? {
                for child in children {
                    pending.append(child)
                }
            }
        }
        return elements
    }

    private func accessibleText(in elements: [any NSAccessibilityProtocol]) -> String {
        var text: [String] = []
        for element in elements {
            let value = element.accessibilityValue()
            text.append(contentsOf: [
                element.accessibilityTitle(), element.accessibilityLabel(), element.accessibilityHelp(),
                value as? String, (value as? NSAttributedString)?.string,
            ].compactMap { $0 })
        }
        return text.joined(separator: "\n")
    }

    private enum EmptyTitle: String, Sendable {
        case environments = "Environments"
        case selection = "Select an Item"
    }

    private func environmentCell(
        in host: NSView, elements: [any NSAccessibilityProtocol], section: VaultSidebarSection
    ) -> NSView? {
        for case let table as NSTableView in elements {
            guard table.isDescendant(of: host), !table.isHiddenOrHasHiddenAncestor,
                  !table.visibleRect.isEmpty, table.convert(table.visibleRect, to: host).midX < host.bounds.width / 4,
                  table.selectedRow >= 0, table.numberOfColumns > 0 else { continue }
            let row = table.selectedRow + (section == .secureNotes ? 1 : 0)
            guard row < table.numberOfRows,
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false),
                  !cell.isHiddenOrHasHiddenAncestor, !cell.visibleRect.isEmpty else { continue }
            return cell
        }
        return nil
    }

    private func emptyTitleImage(
        _ title: EmptyTitle, in host: NSView, elements: [any NSAccessibilityProtocol], section: VaultSidebarSection
    ) -> CGImage? {
        host.displayIfNeeded()
        let view: NSView
        let bitmap: NSBitmapImageRep?
        switch title {
        case .environments:
            guard let cell = environmentCell(in: host, elements: elements, section: section) else { return nil }
            view = cell
            bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(cell.bounds.width * 3), pixelsHigh: Int(cell.bounds.height * 3),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )
            bitmap?.size = cell.bounds.size
        case .selection:
            view = host
            bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)
        }
        guard let bitmap else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let image = bitmap.cgImage,
              let context = CGContext(
                  data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        let area = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(area)
        context.draw(image, in: area)
        return context.makeImage()
    }

    @concurrent
    private static func recognizes(_ title: EmptyTitle, in image: CGImage) async throws -> Bool {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        for (stage, devices) in try request.supportedComputeStageDevices {
            for case .cpu(let cpu) in devices {
                request.setComputeDevice(.cpu(cpu), for: stage)
                break
            }
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results?.contains { observation in
            if title == .selection && observation.boundingBox.midX <= 0.4 { return false }
            return observation.topCandidates(1).first?.string.contains(title.rawValue) == true
        } == true
    }

    private func waitForEmptyTitle(
        _ title: EmptyTitle, in host: NSView, fixture: Fixture,
        until deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(5)
    ) async throws {
        let model = fixture.model
        while true {
            let inTime = ContinuousClock.now < deadline
            try #require(inTime, "The hosted view did not show \(title.rawValue)")
            host.layoutSubtreeIfNeeded()
            let empty = (model.selectedSection == .secureNotes || model.selectedSection == .environments)
                && model.selectedItemId == nil && model.selectedItem(in: fixture.store) == nil
                && model.presentedEditorMode == nil && host.window != nil && host.window?.attachedSheet == nil
            try #require(empty, "Expected an empty detail before checking the sidebar")
            let elements = accessibleElements(in: host)
            let hasDetail = elements.contains {
                $0.accessibilityRole() == .button && $0.accessibilityIdentifier() == "environmentSourceToggle"
            }
            if !hasDetail {
                if accessibleText(in: elements).contains(title.rawValue) { return }
                if let image = emptyTitleImage(title, in: host, elements: elements, section: model.selectedSection),
                   try await Self.recognizes(title, in: image) { return }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func showsMaskedFields(_ fields: [NSTextField], variable: String, sensitive: [String]) -> Bool {
        let strings = fields.map(\.stringValue)
        let visible = strings.joined(separator: "\n")
        let mask = String(repeating: "•", count: 12)
        let accessibleMask = fields.contains {
            $0.stringValue == mask && $0.isAccessibilityElement() && $0.accessibilityRole() == .staticText
                && $0.accessibilityValue() == "Hidden value"
        }
        return strings.contains(variable) && accessibleMask && sensitive.allSatisfy { !visible.contains($0) }
    }

    private func waitForContent(
        _ marker: String, in host: NSView, until deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(5)
    ) async throws {
        while ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            let elements = accessibleElements(in: host)
            if accessibleText(in: elements).contains(marker) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The expected environment presentation did not appear")
    }

    private func waitForContent(
        _ markers: [String],
        in host: NSView,
        failure: Comment
    ) async throws -> (text: String, fields: [NSTextField], controls: [any NSAccessibilityProtocol]) {
        let deadline = ContinuousClock.now + .seconds(5)
        while true {
            host.layoutSubtreeIfNeeded()
            let elements = accessibleElements(in: host)
            let text = accessibleText(in: elements)
            let fields = elements.compactMap { $0 as? NSTextField }.filter {
                $0.window === host.window && !$0.isHiddenOrHasHiddenAncestor && !$0.bounds.isEmpty
            }
            let controls = elements.filter {
                $0.accessibilityRole() == .button && $0.accessibilityIdentifier() == "environmentSourceToggle"
            }
            if controls.count == 1 && markers.allSatisfy({ text.contains($0) }) {
                return (text, fields, controls)
            }
            if ContinuousClock.now >= deadline {
                if text.isEmpty {
                    Issue.record("[environment:empty]")
                } else if controls.count > 1 {
                    Issue.record("[environment:multiple]")
                }
                Issue.record(failure)
                return (text, fields, controls)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func pressSourceToggle(_ controls: [any NSAccessibilityProtocol]) throws {
        try #require(controls.count == 1, "[environment:button]")
        let button = try #require(controls[0] as? NSButton, "[environment:button]")
        let visible = button.window != nil && !button.isHiddenOrHasHiddenAncestor && !button.bounds.isEmpty
        try #require(visible && button.isEnabled && button.isAccessibilityElement(), "[environment:button]")
        let pressed = button.accessibilityPerformPress()
        try #require(pressed, "[environment:press]")
    }

    @Test
    func hostedSidebarOpensTheSameMaskedNoteFromBothCategories() async throws {
        let value = UUID().uuidString
        let fixture = try await Fixture("SAMPLE_VARIABLE=\(value)")
        defer { fixture.harness.cleanup() }
        let model = fixture.model
        let store = fixture.store
        let before = fixture.harness.engine.localChangeCount()
        let copies = fixture.board.changeCount
        let size = CGSize(width: 1280, height: 760)
        let view = MainVaultView(store: store, splitViewModel: model)
            .frame(width: size.width, height: size.height)
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.ignoresMouseEvents = true
        window.contentViewController = controller
        window.orderBack(nil)
        defer { window.orderOut(nil) }

        for section in [VaultSidebarSection.secureNotes, .environments] {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                controller.view.layoutSubtreeIfNeeded()
                if model.presentation.menuState?.marker.window === window { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let owner = try #require(model.presentation.menuState)
            try #require(owner.marker.window === window)
            let mounted: @MainActor () -> Bool = {
                model.presentation.menuState === owner && owner.marker.window === window && window.attachedSheet == nil
            }
            let menu = VaultMenuContext(store: store, model: model, state: owner, hasFocus: mounted)
            let detached = VaultMenuContext(store: store, model: model, state: VaultMenuState(), hasFocus: mounted)
            try #require(menu.navigationAvailable)
            #expect(!detached.ownsSelection)
            #expect(!detached.navigationAvailable)
            let previous = model.selectedSection
            let selection = model.selectedItemId
            detached.go(to: section)
            #expect(model.selectedSection == previous)
            #expect(model.selectedItemId == selection)
            menu.go(to: section)
            #expect(model.selectedSection == section)
            try await waitForEmptyTitle(.environments, in: controller.view, fixture: fixture, until: deadline)
            try await waitForEmptyTitle(.selection, in: controller.view, fixture: fixture)
            try #require(mounted())
            let rows = model.filteredItems(in: store)
            try #require(rows.map(\.id) == [fixture.original.id])
            detached.itemSelection(for: rows).wrappedValue = [fixture.original.id]
            #expect(model.selectedItemId == nil)
            menu.itemSelection(for: rows).wrappedValue = [fixture.original.id]
            #expect(model.selectedItemId == fixture.original.id)
            try await waitForContent("SAMPLE_VARIABLE", in: controller.view)
            let elements = accessibleElements(in: controller.view)
            let text = accessibleText(in: elements)
            let masked = text.contains("Hidden value") && !text.contains(value)
            let exportAvailable = text.contains("Export .env")
            #expect(masked)
            #expect(exportAvailable)
            #expect(fixture.open()?.canExport == true)
        }
        #expect(fixture.board.changeCount == copies)
        #expect(fixture.harness.engine.localChangeCount() == before)
    }

    @Test
    func hostedDetailMasksTheOnlyBodyUntilSourceIsRequested() async throws {
        let value = UUID().uuidString
        let comment = UUID().uuidString
        let variable = "SAMPLE_VARIABLE"
        let fixture = try await Fixture("# \(comment)\n\(variable)=\(value)")
        defer { fixture.harness.cleanup() }
        let root = ItemDetailView(store: fixture.store, splitViewModel: fixture.model, item: fixture.original)
        let controller = NSHostingController(rootView: root)
        let size = CGSize(width: 480, height: 560)
        controller.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.sharingType = .none
        window.ignoresMouseEvents = true
        window.contentViewController = controller
        window.setContentSize(size)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        controller.view.layoutSubtreeIfNeeded()
        let fitting = controller.sizeThatFits(in: size)
        #expect(fitting.width > 0 && fitting.width <= size.width, "[environment:layout]")
        #expect(fitting.height > 0, "[environment:layout]")

        let count = fixture.board.changeCount
        let maskedLabels = [variable, "Hidden value", "View Source"]
        let sensitive = [value, comment, "\(variable)="]
        let initial = try await waitForContent(maskedLabels, in: controller.view, failure: "[environment:rows]")
        let masked = initial.text
        let hidden = sensitive.allSatisfy { !masked.contains($0) }
        #expect(hidden, "[environment:mask]")
        #expect(masked.contains("Export .env"))
        let showsMask = showsMaskedFields(initial.fields, variable: variable, sensitive: sensitive)
        #expect(showsMask, "[environment:mask]")
        let labelled = masked.contains("Hidden value") && masked.contains("View Source")
        #expect(labelled, "[environment:labels]")
        try pressSourceToggle(initial.controls)
        let source = try await waitForContent(
            [comment, value, "Hide Source"], in: controller.view, failure: "[environment:source]"
        )
        let explicit = source.text.contains(value)
        #expect(explicit, "[environment:value]")
        let sourceFields = source.fields.filter { $0.stringValue == fixture.original.notes }
        let visibleSource = sourceFields.count == 1
        #expect(visibleSource, "[environment:value]")
        try pressSourceToggle(source.controls)
        let returned = try await waitForContent(maskedLabels, in: controller.view, failure: "[environment:return]")
        let maskedAgain = sensitive.allSatisfy { !returned.text.contains($0) }
        #expect(maskedAgain, "[environment:remask]")
        let showsMaskAgain = showsMaskedFields(returned.fields, variable: variable, sensitive: sensitive)
        #expect(showsMaskAgain, "[environment:remask]")
        let cleared = sourceFields.allSatisfy {
            $0.stringValue.isEmpty && $0.accessibilityValue()?.isEmpty == true
        }
        #expect(cleared, "[environment:remask]")
        #expect(fixture.board.changeCount == count, "[environment:clipboard]")
    }
}
