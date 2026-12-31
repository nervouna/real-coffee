import AppKit
import RealCoffeeKit
import SwiftUI
import Testing
@testable import RealCoffee

@MainActor
@Suite(.serialized)
struct VaultListLayoutTests {
    @Test(arguments: [CGFloat(240), CGFloat(290)])
    func compactRowsKeepLabelsFallbackAndSelectionAtSupportedWidths(_ width: CGFloat) async throws {
        let harness = TestStoreHarness.make()
        defer { harness.cleanup() }
        let suite = "VaultListLayoutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = VaultSplitViewModel(userDefaults: defaults)
        let store = harness.store
        let login = TestFixtures.login(
            id: "login", name: String(repeating: "Atlas ", count: 30),
            username: "Preview", password: nil, uri: "https://missing.invalid", favorite: true
        )
        var note = TestFixtures.secureNote(id: "note", name: "Bravo", notes: "Concealed")
        note.reprompt = 1
        harness.engine.storedItems = [login, note] + (0..<12).map {
            TestFixtures.secureNote(id: "extra-\($0)", name: "Zulu \($0)", notes: nil)
        }
        _ = try await store.signIn(
            baseUrl: "https://vault.invalid", email: "test@example.invalid",
            masterPassword: harness.engine.expectedMasterPassword
        )
        model.bindNavigation(to: store)
        let menu = VaultMenuContext(store: store, model: model, state: VaultMenuState()) { true }
        menu.sort(by: .name)
        let displayed = model.filteredItems(in: store)
        let ids = displayed.map(\.id)
        let expectedOrder = ids.count == 14 && ids.prefix(2).elementsEqual([login.id, note.id])
        try #require(expectedOrder)
        let icon = store.websiteIconTarget(for: login)
        let target = try #require(icon)
        let fallback = await store.websiteIcon(for: target.version)
        #expect(fallback == nil)
        let selected: Set<String> = [login.id, note.id]
        menu.itemSelection(for: displayed).wrappedValue = selected
        let list = VaultItemList(store: store, splitViewModel: model, displayed: displayed, menu: menu)
        let size = CGSize(width: width, height: 168)
        let host = NSHostingView(rootView: list.frame(width: size.width, height: size.height))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }

        let viewport = model.navigation.viewport
        let regular = try await measure(host, viewport: viewport, count: ids.count)
        menu.compactListBinding.wrappedValue = true
        let compact = try await measure(host, viewport: viewport, count: ids.count, shorterThan: regular)
        #expect(compact[0].height < regular[0].height)
        #expect(compact[1].height < regular[1].height)
        #expect(model.listSelection.ids == selected)
        #expect(model.navigation.viewport === viewport)

        let scroll = try #require(viewport.scrollView)
        let position = VaultViewport.Position(rowID: ids[2], offset: regular[0].height - 1)
        let restored = VaultViewport(restoring: position, store: store)
        restored.attach(scroll, rows: ids)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(restored.pending == nil)
        #expect(restored.position?.rowID == ids[2])
    }

    private func measure(
        _ host: NSView, viewport: VaultViewport, count: Int, shorterThan previous: [CGRect]? = nil
    ) async throws -> [CGRect] {
        let window = try #require(host.window)
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            guard let table = viewport.scrollView?.documentView as? NSTableView, table.numberOfRows == count,
                  table.selectedRowIndexes == IndexSet(integersIn: 0..<2) else { continue }
            let rows = (0..<2).map { window.convertToScreen(table.convert(table.rect(ofRow: $0), to: nil)) }
            if let previous, rows[0].height >= previous[0].height || rows[1].height >= previous[1].height {
                continue
            }
            let frames = accessibleFrames(in: host)
            guard let title = frames["Atlas"], let subtitle = frames["Preview"],
                  let glyph = frames["Login"], let protectedTitle = frames["Bravo"] else { continue }
            let bounds = window.convertToScreen(host.convert(host.bounds, to: nil))
            #expect(bounds.contains(rows[0]) && bounds.contains(rows[1]))
            #expect(frames["Concealed"] == nil)
            #expect(!title.isEmpty && !subtitle.isEmpty && !glyph.isEmpty && !protectedTitle.isEmpty)
            #expect(rows[0].contains(title) && rows[0].contains(subtitle) && rows[0].contains(glyph))
            #expect(rows[1].contains(protectedTitle))
            #expect(title.minY >= subtitle.maxY)
            #expect(glyph.maxX <= title.minX)
            #expect(rows[0].minY >= rows[1].maxY)
            return rows
        }
        throw POSIXError(.ETIMEDOUT)
    }

    private func accessibleFrames(in host: NSView) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        var visited = Set<ObjectIdentifier>()
        var pending: [Any] = [host]
        while let node = pending.popLast() {
            guard let element = node as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(element)).inserted else { continue }
            pending.append(contentsOf: element.accessibilityChildren() ?? [])
            guard element.accessibilityRole() == .staticText || element.accessibilityRole() == .image else { continue }
            let value = element.accessibilityValue()
            let strings = [
                element.accessibilityLabel(), element.accessibilityTitle(), value as? String,
                (value as? NSAttributedString)?.string,
            ].compactMap { $0 }
            for marker in ["Atlas", "Preview", "Login", "Bravo", "Concealed"] {
                if strings.contains(where: { $0.contains(marker) }) { frames[marker] = element.accessibilityFrame() }
            }
        }
        return frames
    }
}
